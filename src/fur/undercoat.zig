//! A coat's undercoat: the dense part of it, as one smooth surface over the skin. It is what throws the coat's shadow on other hair
//! (`fur_coats` in `fur_light.wgsl`). The hair itself can't: long hair beside short, or a lock over its neighbour, would leave an uneven coat full of
//! dark slits, and no hair can tell from the map whether what stands before the sun is its neighbour or the jaw over its neck. The undercoat
//! has no such lumps: it is as high as the shortest hair around lets it be, and rises from there on a gentle slope.
//!
//! Its height is one number for every corner of the mesh, in metres. Corners of the same place share theirs, so it has no gaps at the seams
//! of the length map.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Mesh = @import("../scene/mesh/mesh.zig").Mesh;
const Rect = @import("longest.zig").Rect;

/// How high it is, as a share of the hair. The outermost shell in a shadow map stands there too (`FUR_THROWS` in `fur.wgsl`).
pub const share = 0.55;
/// How far it rises beside shorter hair, in metres a metre (`FUR_STEEP` in `fur_light.wgsl`). The gentler, the shorter the shadow of long hair on
/// what is cut beside it. The steeper, the higher the sun may stand and still find a lump of it before the coat behind (`FUR_GRAZED`).
pub const steep = 0.5;
/// Shorter hair is bare skin, in metres (`fur.wgsl` draws none there).
const bare = 0.0006;

/// The places of a mesh and the ways between them, for every coat on it.
pub const Places = struct {
    /// Which place each corner of the mesh is.
    of: []const u32,
    /// Where the ways of a place start in `ways`, and one more.
    first: []const u32,
    ways: []const Way,
    triangles: []const Triangle,
    /// Which triangles touch each part of the map, `parts` by `parts` of them: where they start in `listed`, and one more.
    begin: []const u32,
    listed: []const u32,

    const parts = 32;
    const Way = struct { to: u32, far: f32, by: u32 };
    /// The places it is of, and where they are in the map.
    const Triangle = struct { corners: [3]u32, uv: [3][2]f32 };

    pub fn init(allocator: Allocator, arena: Allocator, mesh: Mesh) Allocator.Error!Places {
        const count = if (mesh.indices.len != 0) mesh.indices.len / 3 else mesh.vertices.len / 3;
        const of = try allocator.alloc(u32, mesh.vertices.len);
        errdefer allocator.free(of);
        var known: std.AutoHashMapUnmanaged([3]u32, u32) = .empty;
        var at: std.ArrayList([3]f32) = .empty;
        for (mesh.vertices, of) |vertex, *place| {
            // Adding zero makes one of the two zeros.
            const position = [3]f32{ vertex.px + 0.0, vertex.py + 0.0, vertex.pz + 0.0 };
            const slot = try known.getOrPut(arena, @bitCast(position));
            if (!slot.found_existing) {
                slot.value_ptr.* = @intCast(at.items.len);
                try at.append(arena, position);
            }
            place.* = slot.value_ptr.*;
        }
        const triangles = try allocator.alloc(Triangle, count);
        errdefer allocator.free(triangles);
        const first = try allocator.alloc(u32, at.items.len + 1);
        errdefer allocator.free(first);
        const begin = try allocator.alloc(u32, parts * parts + 1);
        errdefer allocator.free(begin);
        @memset(first, 0);
        @memset(begin, 0);
        for (triangles, 0..) |*triangle, index| {
            for (&triangle.corners, &triangle.uv, 0..) |*corner, *uv, side| {
                const vertex = if (mesh.indices.len != 0) mesh.indices[index * 3 + side] else @as(u32, @intCast(index * 3 + side));
                corner.* = of[vertex];
                uv.* = .{ mesh.vertices[vertex].u, mesh.vertices[vertex].v };
            }
            for (triangle.corners) |corner| first[corner + 1] += 2;
            const touched = partsOf(&triangle.uv);
            for (touched.top..touched.bottom) |y| for (touched.left..touched.right) |x| {
                begin[y * parts + x + 1] += 1;
            };
        }
        for (first[1..], first[0..at.items.len]) |*next, before| next.* += before;
        for (begin[1..], begin[0 .. parts * parts]) |*next, before| next.* += before;
        const ways = try allocator.alloc(Way, count * 6);
        errdefer allocator.free(ways);
        const listed = try allocator.alloc(u32, begin[parts * parts]);
        errdefer allocator.free(listed);
        const next_way = try arena.dupe(u32, first[0..at.items.len]);
        const next_listed = try arena.dupe(u32, begin[0 .. parts * parts]);
        for (triangles, 0..) |*triangle, index| {
            for (triangle.corners, 0..) |from, side| for ([_]usize{ (side + 1) % 3, (side + 2) % 3 }) |other| {
                const to = triangle.corners[other];
                ways[next_way[from]] = .{ .to = to, .far = distance(at.items[from], at.items[to]), .by = @intCast(index) };
                next_way[from] += 1;
            };
            const touched = partsOf(&triangle.uv);
            for (touched.top..touched.bottom) |y| for (touched.left..touched.right) |x| {
                listed[next_listed[y * parts + x]] = @intCast(index);
                next_listed[y * parts + x] += 1;
            };
        }
        return .{ .of = of, .first = first, .ways = ways, .triangles = triangles, .begin = begin, .listed = listed };
    }

    pub fn deinit(self: *const Places, allocator: Allocator) void {
        inline for (.{ self.of, self.first, self.ways, self.triangles, self.begin, self.listed }) |part| allocator.free(part);
    }

    pub fn byteCount(self: *const Places) u64 {
        var bytes: u64 = 0;
        inline for (.{ self.of, self.first, self.ways, self.triangles, self.begin, self.listed }) |part| bytes += std.mem.sliceAsBytes(part).len;
        return bytes;
    }

    fn waysOf(self: *const Places, place: u32) []const Way {
        return self.ways[self.first[place]..self.first[place + 1]];
    }

    fn partsOf(uv: *const [3][2]f32) Rect {
        const x = [3]u32{ texelAt(uv[0][0], parts), texelAt(uv[1][0], parts), texelAt(uv[2][0], parts) };
        const y = [3]u32{ texelAt(uv[0][1], parts), texelAt(uv[1][1], parts), texelAt(uv[2][1], parts) };
        return .{ .left = @min(x[0], x[1], x[2]), .top = @min(y[0], y[1], y[2]), .right = @max(x[0], x[1], x[2]) + 1, .bottom = @max(y[0], y[1], y[2]) + 1 };
    }
};

fn distance(a: [3]f32, b: [3]f32) f32 {
    return @sqrt((a[0] - b[0]) * (a[0] - b[0]) + (a[1] - b[1]) * (a[1] - b[1]) + (a[2] - b[2]) * (a[2] - b[2]));
}

/// The texel at `value` of the way across a map of `size` texels.
fn texelAt(value: f32, size: u32) u32 {
    // Also false for what is no number.
    if (!(value > 0)) return 0;
    return @min(@as(u32, @intFromFloat(@min(value, 1) * @as(f32, @floatFromInt(size)))), size - 1);
}

/// How long the hair is, texel by texel, as a share of the coat's length in 255 steps.
pub const Lengths = struct {
    width: u32,
    height: u32,
    texels: []const u8,

    /// Over one triangle, bare texels aside: where a coat ends, or beside a seam, there are some.
    fn shortest(self: *const Lengths, uv: *const [3][2]f32, least: u8) u8 {
        // Well inside of it: beside a seam lies what is of no skin.
        const inside = [_][3]f32{ .{ 0.7, 0.15, 0.15 }, .{ 0.15, 0.7, 0.15 }, .{ 0.15, 0.15, 0.7 }, .{ 0.44, 0.44, 0.12 }, .{ 0.44, 0.12, 0.44 }, .{ 0.12, 0.44, 0.44 }, .{ 0.34, 0.33, 0.33 } };
        var found: u8 = 255;
        var hairy = false;
        for (inside) |of| {
            const x = texelAt(of[0] * uv[0][0] + of[1] * uv[1][0] + of[2] * uv[2][0], self.width);
            const y = texelAt(of[0] * uv[0][1] + of[1] * uv[1][1] + of[2] * uv[2][1], self.height);
            const hair = self.texels[y * self.width + x];
            if (hair < least) continue;
            hairy = true;
            found = @min(found, hair);
        }
        return if (hairy) found else 0;
    }
};

/// One coat's undercoat on one mesh.
pub const Undercoat = struct {
    allocator: Allocator,
    /// The coat's longest hair and a unit of the mesh, both in metres.
    length: f32,
    scale: f32,
    /// The shortest hair of each triangle, and how high the undercoat is at each place.
    shortest: []u8,
    heights: []f32,

    pub fn init(allocator: Allocator, arena: Allocator, places: *const Places, lengths: *const Lengths, length: f32, scale: f32) Allocator.Error!Undercoat {
        const shortest = try allocator.alloc(u8, places.triangles.len);
        errdefer allocator.free(shortest);
        const heights = try allocator.alloc(f32, places.first.len - 1);
        errdefer allocator.free(heights);
        const self: Undercoat = .{ .allocator = allocator, .length = length, .scale = scale, .shortest = shortest, .heights = heights };
        for (places.triangles, shortest) |*triangle, *hair| hair.* = lengths.shortest(&triangle.uv, self.leastHair());
        var turns: Turns = .{ .most = length * share };
        for (heights, 0..) |*height, place| height.* = self.base(places, @intCast(place));
        for (heights, 0..) |height, place| {
            // Only from where a neighbour stands higher.
            for (places.waysOf(@intCast(place))) |way| if (self.heights[way.to] > height) {
                try turns.add(arena, @intCast(place), height);
                break;
            };
        }
        try self.settle(arena, places, &turns);
        return self;
    }

    pub fn deinit(self: *const Undercoat) void {
        self.allocator.free(self.shortest);
        self.allocator.free(self.heights);
    }

    /// The hair changed in `rect` of the map. What comes of it is what `init` would make of the whole. False: nothing here is higher or lower for it.
    pub fn change(self: *const Undercoat, arena: Allocator, places: *const Places, lengths: *const Lengths, rect: Rect) Allocator.Error!bool {
        const parts = Places.parts;
        var turns: Turns = .{ .most = self.length * share };
        // What was as high as hair that has grown lets it be, and what rose from there.
        var grown: std.ArrayList(Grown) = .empty;
        // A texel may lie in two parts.
        const x0, const x1 = .{ rect.left * parts / lengths.width, (rect.right * parts - 1) / lengths.width + 1 };
        const y0, const y1 = .{ rect.top * parts / lengths.height, (rect.bottom * parts - 1) / lengths.height + 1 };
        var lower = false;
        for (y0..y1) |y| for (x0..x1) |x| for (places.listed[places.begin[y * parts + x]..places.begin[y * parts + x + 1]]) |index| {
            const triangle = &places.triangles[index];
            const before = self.shortest[index];
            const now = lengths.shortest(&triangle.uv, self.leastHair());
            if (now == before) continue;
            self.shortest[index] = now;
            for (triangle.corners) |place| {
                const height = self.heights[place];
                if (now > before) {
                    if (height == self.highest(before)) try self.let(arena, &grown, place);
                } else if (self.highest(now) < height) {
                    self.heights[place] = self.highest(now);
                    try turns.add(arena, place, self.heights[place]);
                    lower = true;
                }
            }
        };
        var next: usize = 0;
        while (next < grown.items.len) : (next += 1) {
            const from = grown.items[next];
            for (places.waysOf(from.place)) |way| if (self.heights[way.to] == from.height + self.rise(way)) try self.let(arena, &grown, way.to);
        }
        for (grown.items) |one| {
            var height = @min(self.heights[one.place], self.base(places, one.place));
            for (places.waysOf(one.place)) |way| height = @min(height, self.heights[way.to] + self.rise(way));
            self.heights[one.place] = height;
            try turns.add(arena, one.place, height);
        }
        if (!lower and grown.items.len == 0) return false;
        try self.settle(arena, places, &turns);
        return true;
    }

    const Grown = struct { place: u32, height: f32 };

    /// A place's height no longer holds.
    fn let(self: *const Undercoat, arena: Allocator, grown: *std.ArrayList(Grown), place: u32) Allocator.Error!void {
        try grown.append(arena, .{ .place = place, .height = self.heights[place] });
        self.heights[place] = std.math.inf(f32);
    }

    /// From every place that has a turn as far as it makes others lower.
    fn settle(self: *const Undercoat, arena: Allocator, places: *const Places, turns: *Turns) Allocator.Error!void {
        for (0..Turns.steps) |step| while (turns.next(step)) |place| {
            const height = self.heights[place];
            // It has come down since, and had its turn there.
            if (turns.stepOf(height) < step) continue;
            for (places.waysOf(place)) |way| {
                const there = height + self.rise(way);
                // Nor where it is no number: a model may have such a corner.
                if (!(there < self.heights[way.to])) continue;
                self.heights[way.to] = there;
                try turns.add(arena, way.to, there);
            }
        };
    }

    fn rise(self: *const Undercoat, way: Places.Way) f32 {
        return way.far * self.scale * steep;
    }

    fn leastHair(self: *const Undercoat) u8 {
        return @intFromFloat(@min(@ceil(bare / self.length * 255), 255));
    }

    /// How high hair of this length lets it be.
    fn highest(self: *const Undercoat, hair: u8) f32 {
        return @as(f32, @floatFromInt(hair)) / 255 * self.length * share;
    }

    /// What the hair at a place itself lets it be.
    fn base(self: *const Undercoat, places: *const Places, place: u32) f32 {
        var hair: u8 = 255;
        for (places.waysOf(place)) |way| hair = @min(hair, self.shortest[way.by]);
        return self.highest(hair);
    }
};

/// Places that wait, the lowest first in steps of a part of the hair's length: so one seldom gets its height twice.
const Turns = struct {
    most: f32,
    list: std.ArrayList(Turn) = .empty,
    newest: [steps]u32 = @splat(none),

    const steps = 256;
    const none = std.math.maxInt(u32);
    const Turn = struct { place: u32, next: u32 };

    fn stepOf(self: *const Turns, height: f32) usize {
        return @intFromFloat(@min(height / self.most * steps, steps - 1));
    }

    fn add(self: *Turns, arena: Allocator, place: u32, height: f32) Allocator.Error!void {
        const step = self.stepOf(height);
        try self.list.append(arena, .{ .place = place, .next = self.newest[step] });
        self.newest[step] = @intCast(self.list.items.len - 1);
    }

    fn next(self: *Turns, step: usize) ?u32 {
        if (self.newest[step] == none) return null;
        const turn = self.list.items[self.newest[step]];
        self.newest[step] = turn.next;
        return turn.place;
    }
};

const testing = std.testing;

/// A ball of `across` by `down` squares, its map wrapped around it once: the corners at the seam and at the poles are there more than once.
fn ball(arena: Allocator, radius: f32, across: u32, down: u32) !Mesh {
    const vertices = try arena.alloc(@import("../scene/mesh/mesh.zig").Vertex, (across + 1) * (down + 1));
    for (vertices, 0..) |*vertex, index| {
        const u = @as(f32, @floatFromInt(index % (across + 1))) / @as(f32, @floatFromInt(across));
        const v = @as(f32, @floatFromInt(index / (across + 1))) / @as(f32, @floatFromInt(down));
        const around = if (u == 1) 0 else u * std.math.tau;
        const out = [3]f32{ @sin(v * std.math.pi) * @cos(around), @cos(v * std.math.pi), @sin(v * std.math.pi) * @sin(around) };
        const at = if (v == 0 or v == 1) [3]f32{ 0, out[1], 0 } else out;
        vertex.* = .{ .px = at[0] * radius, .py = at[1] * radius, .pz = at[2] * radius, .nx = at[0], .ny = at[1], .nz = at[2], .u = u, .v = v };
    }
    const indices = try arena.alloc(u32, across * down * 6);
    for (0..across * down) |square| {
        const corner: u32 = @intCast(square / across * (across + 1) + square % across);
        indices[square * 6 ..][0..6].* = .{ corner, corner + 1, corner + across + 1, corner + 1, corner + across + 2, corner + across + 1 };
    }
    return .{ .vertices = vertices, .indices = indices, .allocator = arena };
}

test "undercoat: beside a cut it is as high as the cut hair, and rises from there on a gentle slope to the long hair's" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const side = 64;
    var texels: [side * side]u8 = @splat(255);
    for (0..side) |y| for (28..36) |x| {
        texels[y * side + x] = 25;
    };
    const length = 0.1;
    // In a mesh of centimetres.
    const mesh = try ball(arena, 60, 96, 48);
    const places = try Places.init(arena, arena, mesh);
    const found = try Undercoat.init(arena, arena, &places, &.{ .width = side, .height = side, .texels = &texels }, length, 0.01);
    const row = 24 * 97;
    try testing.expectApproxEqAbs(share * length * 25.0 / 255.0, found.heights[places.of[row + 48]], 1e-6);
    try testing.expectApproxEqAbs(share * length, found.heights[places.of[row + 84]], 1e-6);
    for (row + 48..row + 84) |index| {
        const climb = found.heights[places.of[index + 1]] - found.heights[places.of[index]];
        try testing.expect(climb >= 0 and climb <= steep * 0.6 * std.math.tau / 96.0 + 1e-6);
    }
    // The seam is one place, though its corners are at both ends of the map.
    for (0..49) |down| try testing.expectEqual(places.of[down * 97], places.of[down * 97 + 96]);
}

test "undercoat: bare skin has none, and a bare texel beside a seam takes none away" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const places = try Places.init(arena, arena, try ball(arena, 0.4, 32, 16));
    const bald: [16]u8 = @splat(0);
    for ((try Undercoat.init(arena, arena, &places, &.{ .width = 4, .height = 4, .texels = &bald }, 0.08, 1)).heights) |height| try testing.expectEqual(0, height);
    var edged: [64 * 64]u8 = @splat(255);
    for (0..64) |y| edged[y * 64] = 0;
    for ((try Undercoat.init(arena, arena, &places, &.{ .width = 64, .height = 64, .texels = &edged }, 0.08, 1)).heights) |height| try testing.expectApproxEqAbs(share * 0.08, height, 1e-6);
}

test "undercoat: strokes that cut and grow hair leave exactly what the whole map gives" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var random = std.Random.DefaultPrng.init(3);
    const dice = random.random();
    const places = try Places.init(arena, arena, try ball(arena, 0.3, 60, 30));
    // Also where no side is a multiple of `Places.parts`.
    for ([_][2]u32{ .{ 96, 64 }, .{ 50, 30 } }) |size| {
        const width, const height = size;
        const texels = try arena.alloc(u8, width * height);
        for (texels) |*texel| texel.* = dice.intRangeAtMost(u8, 100, 255);
        const lengths: Lengths = .{ .width = width, .height = height, .texels = texels };
        const live = try Undercoat.init(arena, arena, &places, &lengths, 0.09, 1);
        for (0..60) |_| {
            const left = dice.uintLessThan(u32, width - 1);
            const top = dice.uintLessThan(u32, height - 1);
            const rect: Rect = .{ .left = left, .top = top, .right = @min(left + dice.intRangeAtMost(u32, 1, 24), width), .bottom = @min(top + dice.intRangeAtMost(u32, 1, 24), height) };
            // Shaved, cut, uneven or grown.
            const low, const high = ([_][2]u8{ .{ 0, 0 }, .{ 20, 60 }, .{ 0, 255 }, .{ 200, 255 } })[dice.uintLessThan(usize, 4)];
            for (rect.top..rect.bottom) |y| for (rect.left..rect.right) |x| {
                texels[y * width + x] = dice.intRangeAtMost(u8, low, high);
            };
            const before = try arena.dupe(f32, live.heights);
            const changed = try live.change(arena, &places, &lengths, rect);
            const whole = try Undercoat.init(arena, arena, &places, &lengths, 0.09, 1);
            try testing.expectEqualSlices(u8, whole.shortest, live.shortest);
            try testing.expectEqualSlices(f32, whole.heights, live.heights);
            if (!changed) try testing.expectEqualSlices(f32, before, live.heights);
        }
    }
}

test "undercoat: a model with a corner that is nowhere, or a size that is no number, comes to an end" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const nan = std.math.nan(f32);
    const texels = [_]u8{ 255, 90, 180, 40 };
    for ([_][2]f32{ .{ nan, 1 }, .{ 0, nan }, .{ 0, std.math.inf(f32) } }) |one| {
        const mesh = try ball(arena, 0.3, 24, 12);
        @constCast(mesh.vertices)[5 * 25 + 3].px += one[0];
        const places = try Places.init(arena, arena, mesh);
        const coat = try Undercoat.init(arena, arena, &places, &.{ .width = 2, .height = 2, .texels = &texels }, 0.09, one[1]);
        for (coat.heights) |height| try testing.expect(height >= 0 and height <= share * 0.09 + 1e-6);
    }
}
