//! Direct simulation checks. No graphics device is involved.
const std = @import("std");
const m = @import("../math/vec.zig");
const c = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Snapshot = @import("../ecs/world_snapshot.zig").WorldSnapshot;
const Registry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Library = @import("../animation/library.zig").Library;
const surface = @import("surface.zig");
const stroke = @import("stroke.zig");
const blade = @import("blade.zig");
const codec = @import("codec.zig");
const save = @import("../save/save.zig");
const alloc = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const vec = m.vec3;
const Hit = surface.Hit;

const Ball = struct {
    world: World,
    library: Library,
    cache: surface.Cache = .{},
    id: u32,

    fn init() !Ball {
        var world = World.init(alloc);
        errdefer world.deinit();
        const id = try world.createNamedEntity("Coat");
        var mesh: c.MeshRenderer = .{};
        mesh.setMesh("sphere");
        try world.setComponent(id, c.MeshRenderer, mesh);
        try world.setComponent(id, c.Transform, .{});
        try world.setComponent(id, c.Fur, .{ .length = 0.08, .gravity = 0, .clump = 0, .curl = 0 });
        var mark: c.Persist = .{};
        @memcpy(mark.key[0..3], "fox");
        mark.key_len = 3;
        try world.setComponent(id, c.Persist, mark);
        return .{ .world = world, .library = Library.init(alloc), .id = id };
    }
    fn deinit(self: *Ball) void {
        self.cache.deinit(alloc);
        self.library.deinit();
        self.world.deinit();
    }
    fn animal(self: *Ball) !*surface.Animal {
        return self.cache.get(alloc, &self.world, &self.library, self.id, 0);
    }
    fn point(self: *Ball) !Hit {
        const live = try self.animal();
        return live.raycast(surface.Ray.init(vec(0, 0, 2), vec(0, 0, -4)), 3) orelse error.NoHit;
    }
    fn apply(self: *Ball, hit: Hit, options: stroke.Options) !stroke.Result {
        return stroke.apply(&self.world, self.id, try self.animal(), hit, options);
    }
    fn digest(self: *Ball) u64 {
        // The bytes themselves, not `Patch.digest`: how that one is reckoned may change.
        const patch = self.world.fur_edits.by_entity.getPtr(self.id).?;
        var hash = std.hash.Wyhash.init(patch.key);
        for (patch.tiles, 0..) |slot, at| if (slot) |tile| {
            hash.update(std.mem.asBytes(&@as(u32, @intCast(at))));
            hash.update(std.mem.asBytes(&tile.pixels));
        };
        return hash.final();
    }
};

test "Fur wind outside its range is refused in a scene and a tool edit, and held on restore" {
    const prefab = @import("../scene/prefab.zig");
    const serialization = @import("../scene/serialization.zig");
    const fields =
        \\{"wind":[1e25,1e25,1e25]}
    ;
    const scene =
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Ball","parent":null,"components":{
        \\"Transform":{},"MeshRenderer":{"mesh":"sphere"},"Fur":
    ++ fields ++ "}}]}";
    var registry = Registry.init(alloc);
    defer registry.deinit();
    try c.registerBuiltins(&registry);
    var prefabs = prefab.Library.init(alloc, &registry, null);
    defer prefabs.deinit();
    var ball = try Ball.init();
    defer ball.deinit();
    var diag = prefab.Diag{};
    try std.testing.expectError(error.InvalidValue, prefab.loadText(&prefabs, &ball.world, scene, &diag, null));
    try expect(std.mem.indexOf(u8, diag.message(), "Fur.wind") != null);

    const schema = try @import("../schema/schema.zig").componentSchema(alloc, &c.fur_meta);
    defer alloc.free(schema);
    var doc = try std.json.parseFromSlice(std.json.Value, alloc, schema, .{});
    defer doc.deinit();
    const item = doc.value.object.get("properties").?.object.get("wind").?.object.get("items").?.object;
    try equal(@as(i64, -32), item.get("minimum").?.integer);
    try equal(@as(i64, 32), item.get("maximum").?.integer);

    const coat = ball.world.getComponentMut(ball.id, c.Fur).?;
    try std.testing.expectError(error.InvalidValue, serialization.applyComponentJsonText(alloc, &c.fur_meta, @ptrCast(coat), fields, &diag));
    try equal(@as(f32, 0), coat.wind[0]);
    const access = @import("../ecs/field_access.zig");
    access.writeLanes(@ptrCast(coat), c.fur_meta.field("wind").?, .{ -1e25, 2, 1e25, 0 });
    try equal(vec(-32, 2, 32), coat.wind);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, fields, .{});
    defer parsed.deinit();
    diag = .{ .hold_range = true };
    try serialization.applyComponentJsonDiag(&c.fur_meta, @ptrCast(coat), parsed.value, &diag);
    try equal(vec(32, 32, 32), coat.wind);
    for (std.enums.values(stroke.Tool)) |tool| {
        const hit = try ball.point();
        try expect(std.math.isFinite(hit.distance));
        _ = try ball.apply(hit, .{ .tool = tool, .radius = 0.1 });
    }
}

test "Fur wind limits apply to Lua edits and batches before any lane changes" {
    const support = @import("../scripting/test_support.zig");
    var harness: support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/wind.lua",
        \\function on_update(self)
        \\  self:set("Fur", {wind={-32,0,32}})
        \\  for _,bad in ipairs({1e25,-33,0/0,math.huge}) do
        \\    assert(not pcall(self.set,self,"Fur",{wind={1,bad,2}}))
        \\    assert(not pcall(self.set,self,"Fur",{wind={z=bad}}))
        \\    assert(not pcall(zigame.world.set_many,{self},"Fur","wind",{1},{bad}))
        \\    local wind = self:get("Fur").wind
        \\    assert(wind.x == -32 and wind.y == 0 and wind.z == 32)
        \\  end
        \\  zigame.world.set_many({self},"Fur","wind",nil,{-1})
        \\end
    );
    const id = try harness.spawnScript("Ball", "scripts/wind.lua");
    try harness.world.setComponent(id, c.Fur, .{});
    harness.runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();
    try equal(vec(-32, -1, 32), harness.world.getComponent(id, c.Fur).?.wind);
}

test "Fur wind and invalid coordinates cannot turn a missed triangle into a texel" {
    const maps = @import("maps.zig");
    var ball = try Ball.init();
    defer ball.deinit();
    const grid = &(try ball.animal()).maps;
    const labels = try alloc.alloc(u8, grid.width * grid.height);
    defer alloc.free(labels);
    @memset(labels, 7);
    grid.regions = labels;
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), std.math.floatMax(f32) }) |bad| {
        try expect(surface.intersection(vec(bad, 0, 0), vec(0, bad, 0), vec(-1, -1, 0)) == null);
        for ([_]m.Vec{ vec(bad, 0, 0), vec(0, bad, 0) }) |uv| {
            try equal(@as(u8, 0), grid.region(uv));
            try equal(maps.unpack(maps.defaults[0]), grid.sample(uv));
            try equal(maps.unpack(maps.defaults[2]), grid.state(uv));
        }
    }
    // Even a native caller can bypass the scene reader. Exercise the original
    // overflow all the way through the ray and every stroke.
    ball.world.getComponentMut(ball.id, c.Fur).?.wind = vec(1e25, 1e25, 1e25);
    for (std.enums.values(stroke.Tool)) |tool| {
        const hit = try ball.point();
        try expect(std.math.isFinite(hit.distance));
        _ = try ball.apply(hit, .{ .tool = tool });
    }
}

test "Fur ray touches tips, misses beyond range, follows translation rotation and nonuniform scale" {
    var ball = try Ball.init();
    defer ball.deinit();
    const hit = try ball.point();
    try std.testing.expectApproxEqAbs(@as(f32, 1.42), hit.distance, 0.001);
    try expect(hit.normal[2] > 0.99 and hit.point[2] > hit.root[2] + 0.075);
    try expect((try ball.animal()).raycast(hit.ray, 1) == null);
    try equal(0, ball.world.fur_edits.by_entity.count());
    try ball.world.setComponent(ball.id, c.Transform, .{ .position = vec(3, -2, 1), .rotation = m.quatFromAxisAngle(m.vec3_up, std.math.pi * 0.5), .scale = vec(2, 1, 0.5) });
    const moved = (try ball.animal()).raycast(surface.Ray.init(vec(3, -2, 3), m.vec3_forward), 4) orelse return error.NoHit;
    try std.testing.expectApproxEqAbs(@as(f32, 0.92), moved.distance, 0.002);
    try expect((try ball.apply(moved, .{ .tool = .wet })).changed > 0);
}

test "Fur falls flat where it is wet or muddy, and stands up again once it is clean and dry" {
    var ball = try Ball.init();
    defer ball.deinit();
    const dry = try ball.point();
    const fluff = dry.point[2] - dry.root[2];
    for ([_]stroke.Tool{ .wet, .dirt }, [_]f32{ 0.5, 0.8 }) |tool, most| {
        for (0..3) |_| _ = try ball.apply(dry, .{ .tool = tool, .radius = 0.4 });
        const flat = try ball.point();
        try expect(flat.point[2] - flat.root[2] < most * fluff and flat.point[2] > flat.root[2] + 0.01);
        for (0..3) |_| _ = try ball.apply(flat, .{ .tool = tool, .radius = 0.5, .strength = -1 });
        try std.testing.expectApproxEqAbs(dry.distance, (try ball.point()).distance, 0.0001);
    }
    // Hair is down well before it is soaked through, so that one pass of water shows.
    _ = try ball.apply(dry, .{ .tool = .wet, .radius = 0.4, .strength = 0.62 });
    const damp = try ball.point();
    _ = try ball.apply(damp, .{ .tool = .wet, .radius = 0.5 });
    try std.testing.expectApproxEqAbs(damp.distance, (try ball.point()).distance, 0.0005);
}

test "Fur plane and capsule meet the bend, respect the guard and miss beyond the edge" {
    const hair = blade.Hair{ .root = vec(0, 0, 0), .half = vec(0.01, 0.04, 0), .tip = vec(0.04, 0.08, 0) };
    var head = blade.Blade{ .center = hair.at(0.5), .axis = m.vec3_up, .radius = 0.002, .guard = 0 };
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), head.clip(hair, 0.08), 0.0001);
    head.center = vec(0.02, 0.04, 0);
    try equal(@as(f32, 1), head.clip(hair, 0.08));
    head.center = vec(0.01, 0.04, -0.01);
    head.end = vec(0.01, 0.04, 0.01);
    const cut = head.clip(hair, 0.08);
    try expect(cut > 0.46 and cut < 0.5);
    head.guard = 0.06;
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), head.clip(hair, 0.08), 0.0001);
}

test "Fur repeat clip keeps exact bytes, returns colour and samples, grows only to its original length" {
    var ball = try Ball.init();
    defer ball.deinit();
    const hit = try ball.point();
    const opt = stroke.Options{ .tool = .cut, .radius = 0.08, .guard = 0.006 };
    const first = try ball.apply(hit, opt);
    try expect(first.changed > 0 and first.removed > 0 and first.count == 6 and first.color[0] > 0.99);
    const digest = ball.digest();
    const second = try ball.apply(hit, opt);
    try equal(0, second.changed);
    try equal(digest, ball.digest());
    const trimmed = try ball.point();
    try expect(trimmed.distance > hit.distance + 0.04);
    try expect((try ball.apply(hit, .{ .tool = .grow, .radius = 0.2 })).changed > 0);
    try std.testing.expectApproxEqAbs(hit.distance, (try ball.point()).distance, 0.001);
}

test "Fur brush crosses the UV seam. Dye, wetness and dirt leave the opposite side alone" {
    var ball = try Ball.init();
    defer ball.deinit();
    const live = try ball.animal();
    const part = live.parts[0];
    var seam = m.vec3_zero;
    for (part.mesh.vertices, part.roots) |vert, root| if (vert.u < 0.001 and @abs(vert.v - 0.5) < 0.001) {
        seam = root;
        break;
    };
    const hit = live.raycast(surface.Ray.init(surface.scale(seam, 4), -seam), 3) orelse return error.NoHit;
    try expect((try ball.apply(hit, .{ .tool = .brush, .direction = m.vec3_up, .radius = 0.12 })).changed > 0);
    const middle = live.maps.width * live.maps.height / 2;
    for ([2]usize{ middle, middle + live.maps.width - 1 }) |idx| {
        try expect(live.maps.pixels[0][idx][1] > 185);
        try expect(live.maps.pixels[2][idx][2] > 200);
    }
    const far = middle + live.maps.width / 2;
    try equal(0, live.maps.pixels[2][far][2]);
    for ([_]stroke.Tool{ .wet, .dirt }, 0..) |tool, lane| {
        _ = try ball.apply(hit, .{ .tool = tool, .strength = 1, .radius = 0.12 });
        try equal(255, live.maps.pixels[2][middle][lane]);
        _ = try ball.apply(hit, .{ .tool = tool, .strength = -1, .radius = 0.12 });
        try equal(0, live.maps.pixels[2][middle][lane]);
    }
    const dye = try ball.apply(hit, .{ .tool = .dye, .color = vec(0, 0, 1), .radius = 0.15 });
    try expect(dye.changed > 0);
    try equal(255, live.maps.pixels[1][far][0]);
    try expect(live.maps.pixels[1][middle][0] < 100);
}

test "Fur Persist, world rewind and in-memory copies retain exact tiles. Bad data is refused" {
    var ball = try Ball.init();
    defer ball.deinit();
    var registry = Registry.init(alloc);
    defer registry.deinit();
    try c.registerBuiltins(&registry);
    const hit = try ball.point();
    const before = try save.write(alloc, &ball.world, &registry, .{});
    defer alloc.free(before);
    try expect(std.mem.indexOf(u8, before, "\"fur\"") == null);
    var ink = [_]u8{ 0, 0, 0, 128 };
    const stamp = stroke.Options{ .tool = .dirt, .stencil = .{ .width = 1, .height = 1, .rgba = &ink } };
    try expect((try ball.apply(hit, stamp)).changed > 0);
    const digest = ball.digest();
    const text = try save.write(alloc, &ball.world, &registry, .{});
    defer alloc.free(text);
    try expect(text.len < before.len + 8192);
    var rewind = try Snapshot.capture(alloc, &ball.world);
    defer rewind.deinit(alloc);
    const patch = ball.world.fur_edits.by_entity.getPtr(ball.id).?;
    const raw = try codec.snapshot(alloc, patch);
    defer alloc.free(raw);
    try std.testing.expectError(error.Malformed, codec.parse(alloc, raw[0 .. raw.len - 1], patch.key));
    try std.testing.expectError(error.Malformed, codec.parse(alloc, raw, patch.key +% 1));
    _ = try ball.apply(hit, .{ .tool = .wet });
    try expect(ball.digest() != digest);
    try rewind.restore(&ball.world);
    try equal(digest, ball.digest());
    _ = try save.read(alloc, &ball.world, &registry, before);
    try equal(0, ball.world.fur_edits.by_entity.count());
    _ = try ball.apply(hit, stamp);
    try equal(digest, ball.digest());
    _ = try ball.apply(hit, .{ .tool = .wet });
    _ = try save.read(alloc, &ball.world, &registry, text);
    try equal(digest, ball.digest());
    ball.world.destroyEntity(ball.id);
    try equal(0, ball.world.fur_edits.by_entity.count());
}

test "Fur overlapping guarded passes leave one length across a curved surface" {
    var ball = try Ball.init();
    defer ball.deinit();
    const live = try ball.animal();
    const first = try ball.point();
    const second = live.raycast(surface.Ray.init(vec(0.08, 0, 2), vec(0, 0, -1)), 3) orelse return error.NoHit;
    const opt = stroke.Options{ .tool = .cut, .radius = 0.12, .guard = 0.014 };
    const left = try ball.apply(first, opt);
    const right = try ball.apply(second, opt);
    try expect(left.changed > 100 and right.changed > 100);
    var changed: u32 = 0;
    for (live.maps.pixels[0]) |pixel| {
        if (pixel[3] == 255) continue;
        try equal(45, pixel[3]); // ceil(255 * 14 / 80)
        changed += 1;
    }
    try equal(left.changed + right.changed, changed);
    try equal(0, (try ball.apply(first, opt)).changed);
    try equal(0, (try ball.apply(second, opt)).changed);
}

test "Fur cut leaves no long hair in the blend along the edge of a map piece, and nothing beyond it changes" {
    var ball = try Ball.init();
    defer ball.deinit();
    var mesh: c.MeshRenderer = .{};
    mesh.setMesh("plane");
    try ball.world.setComponent(ball.id, c.MeshRenderer, mesh);
    try ball.world.setComponent(ball.id, c.Transform, .{
        .rotation = m.quatFromAxisAngle(vec(1, 0, 0), std.math.pi / 2.0),
        .scale = vec(0.02, 0.02, 0.02),
    });
    const float = @import("maps.zig").float;
    const live = try ball.animal();
    const part = &live.parts[0];
    const size = float(live.maps.width);
    // A piece in the middle of the map. Its edges run 0.4 of a texel past a
    // texel's side, so the blend there still takes a tenth from the next row out.
    const low = 100.4 / size;
    const high = 300.6 / size;
    const vertices = try alloc.dupe(@TypeOf(part.mesh.vertices[0]), part.mesh.vertices);
    defer alloc.free(vertices);
    for (vertices) |*vertex| {
        vertex.u = low + (high - low) * vertex.u;
        vertex.v = low + (high - low) * vertex.v;
    }
    part.mesh.vertices = vertices;
    const cut = try ball.apply(try ball.point(), .{ .tool = .cut, .radius = 0.4, .guard = 0.01 });
    try expect(cut.changed > 200 * 200);
    for (0..1001) |step| {
        const along = low + (high - low) * float(step) / 1000;
        for ([4]m.Vec{ vec(low, along, 0), vec(high, along, 0), vec(along, low, 0), vec(along, high, 0) }) |uv| {
            try std.testing.expectApproxEqAbs(@as(f32, 32.0 / 255.0), live.maps.sample(uv)[3], 0.0001);
        }
    }
    for (live.maps.pixels[0], 0..) |pixel, idx| {
        const col = idx % live.maps.width;
        const row = idx / live.maps.width;
        const inside = @min(col, row) >= 99 and @max(col, row) <= 301;
        if (!inside) try equal(255, pixel[3]);
    }
}

test "Fur root regions gate every stroke, including a crossing blade and both edges of a seam" {
    var ball = try Ball.init();
    defer ball.deinit();
    const live = try ball.animal();
    try equal(0, (try ball.point()).region);
    try expect(live.maps.regions == null);
    const part = live.parts[0];
    var seam = m.vec3_zero;
    for (part.mesh.vertices, part.roots) |vert, root| if (vert.u < 0.001 and @abs(vert.v - 0.5) < 0.001) {
        seam = root;
        break;
    };
    const ray = surface.Ray.init(surface.scale(seam, 4), -seam);
    const hit = live.raycast(ray, 3) orelse return error.NoHit;
    const labels = try alloc.alloc(u8, live.maps.original.len);
    defer alloc.free(labels);
    const mid = labels.len / 2;
    @memset(labels[0..mid], 1);
    @memset(labels[mid..], 255);
    live.maps.regions = labels;
    try equal(1, live.maps.region(vec(0, 0.49999, 0)));
    try equal(255, live.maps.region(vec(1, 0.50001, 0)));
    try equal(255, live.maps.region(vec(1, 1, 0)));
    const labelled = live.raycast(ray, 3) orelse return error.NoHit;
    try equal(live.maps.region(labelled.uv), labelled.region);
    var mask: stroke.Regions = .empty;
    mask.set(255);
    for ([_]stroke.Tool{ .brush, .dye, .wet, .dirt, .cut, .grow }) |tool| {
        const result = try ball.apply(hit, .{ .tool = tool, .regions = mask, .radius = 0.12, .direction = m.vec3_up, .color = vec(1, 0, 0) });
        try expect(result.changed > 0);
        if (tool == .cut) {
            for ([2]usize{ mid, mid + live.maps.width - 1 }) |idx| try equal(16, live.maps.pixels[0][idx][3]);
        }
    }
    const center = hit.root + surface.scale(hit.normal, 0.02);
    const blade_cut = try ball.apply(hit, .{ .tool = .cut, .regions = mask, .radius = 0.1, .center = center });
    try expect(blade_cut.changed > 0);
    const capsule = try ball.apply(hit, .{ .tool = .cut, .regions = mask, .radius = 0.04, .center = center, .end = center - surface.scale(hit.normal, 0.04) });
    try expect(capsule.changed > 0);
    for (live.maps.pixels, @import("maps.zig").defaults) |plane, blank| {
        for (plane[0..mid]) |pixel| try equal(blank, pixel);
    }
    mask.set(1);
    try expect((try ball.apply(hit, .{ .tool = .cut, .regions = mask, .radius = 0.1 })).changed > 0);
    try equal(16, live.maps.pixels[0][mid - 1][3]);
}

test "Fur Lua reads unblended labels, validates region lists and keeps snapshots across region changes" {
    const support = @import("../scripting/test_support.zig");
    var library = Library.init(alloc);
    defer library.deinit();
    var harness: support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    library.setRoot(harness.root());
    harness.runtime.animation_library = &library;
    try harness.tmp.dir.createDirPath(std.testing.io, "assets");
    const pixels = try alloc.alloc([4]u8, 128 * 128);
    defer alloc.free(pixels);
    @memset(pixels[0 .. 128 * 64], .{ 7, 7, 7, 255 });
    @memset(pixels[128 * 64 ..], .{ 231, 231, 231, 255 });
    const png = try @import("../image/png.zig").encodeRgba(alloc, 128, 128, std.mem.sliceAsBytes(pixels));
    defer alloc.free(png);
    try harness.write("assets/parts.png", png);
    try harness.write("scripts/stroke.lua",
        \\function on_update(self)
        \\  local f = zigame.fur
        \\  local function hit() return assert(f.raycast(self,{0,0,2},{0,0,-1})) end
        \\  assert(hit().region == 0)
        \\  assert(f.dirt(self,hit(),{region=7}) == 0)
        \\  self:set("Fur",{region_map="assets/parts.png"})
        \\  local h = hit()
        \\  assert(h.region == (h.uv.y < 0.5 and 7 or 231))
        \\  assert(f.snapshot(self) == "")
        \\  for _,bad in ipairs({-1,256,0.5,"7",false,{7,256},{7,true},{[2]=7}}) do
        \\    assert(not pcall(f.wet,self,h,{region=bad}))
        \\  end
        \\  assert(f.wet(self,h,{region={}}) == 0)
        \\  assert(f.wet(self,h,{region={0,255}}) == 0)
        \\  assert(h.length > 0)
        \\  assert(f.snapshot(self) == "")
        \\  assert(f.wet(self,h,{radius=0.12,region=7}) > 0)
        \\  assert(f.wet(self,h,{radius=0.12,region={7,231}}) > 0)
        \\  assert(hit().wet > 0.9 and hit().dirt == 0 and h.wet == 0)
        \\  local bytes = f.snapshot(self)
        \\  self:set("Fur",{region_map=""})
        \\  assert(hit().region == 0 and f.snapshot(self) == bytes)
        \\  assert(f.dirt(self,h,{region=0,radius=0.12}) > 0)
        \\  assert(f.restore(self,bytes))
        \\  self:set("Fur",{region_map="assets/parts.png"})
        \\  h = hit() -- wet hair lies flat, so the ray may meet the other half
        \\  assert(h.region == (h.uv.y < 0.5 and 7 or 231) and f.snapshot(self) == bytes)
        \\end
    );
    const id = try harness.spawnScript("Animal", "scripts/stroke.lua");
    var mesh: c.MeshRenderer = .{};
    mesh.setMesh("sphere");
    try harness.world.setComponent(id, c.MeshRenderer, mesh);
    try harness.world.setComponent(id, c.Fur, .{ .gravity = 0, .clump = 0, .curl = 0 });
    try harness.world.setComponent(id, c.Transform, .{});
    harness.runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();
    try expect(harness.world.fur_edits.by_entity.count() == 1);
}

test "Fur cached UV spans and the bounded fallback write identical tiles" {
    var cached = try Ball.init();
    defer cached.deinit();
    var direct = try Ball.init();
    defer direct.deinit();
    const ready = try cached.animal();
    const plain = try direct.animal();
    plain.remaining_rows = 0;
    const initial = ready.remaining_rows;
    for ([_]f32{ -0.1, 0.0, 0.13 }) |offset| {
        const ray = surface.Ray.init(vec(offset, 0.028, 2), vec(0, 0, -1));
        const hit = ready.raycast(ray, 3) orelse return error.NoHit;
        try equal(hit.region, plain.raycast(ray, 3).?.region);
        for ([_]stroke.Tool{ .wet, .brush, .dye, .cut, .grow, .dirt }) |tool| {
            const options = stroke.Options{ .tool = tool, .radius = 0.11, .strength = 0.54, .color = vec(0.72, 0.16, 0.38) };
            const fast = try cached.apply(hit, options);
            const slow = try direct.apply(hit, options);
            try equal(slow.changed, fast.changed);
            try equal(slow.removed, fast.removed);
            try equal(direct.digest(), cached.digest());
        }
    }
    try expect(ready.remaining_rows < initial);
    try equal(0, plain.remaining_rows);
}

test "Fur guard on a steep surface does not mistake the same face for a blocker" {
    var ball = try Ball.init();
    defer ball.deinit();
    var mesh: c.MeshRenderer = .{};
    mesh.setMesh("plane");
    try ball.world.setComponent(ball.id, c.MeshRenderer, mesh);
    const tilt = 0.14;
    try ball.world.setComponent(ball.id, c.Transform, .{
        .rotation = m.quatFromAxisAngle(vec(1, 0, 0), tilt),
        .scale = vec(0.1, 0.1, 0.1),
    });
    const live = try ball.animal();
    const hit = Hit{
        .ray = surface.Ray.init(vec(0, 0, 1), vec(0, 0, -1)),
        .normal = vec(0, @cos(tilt), @sin(tilt)),
        .point = m.vec3_zero,
        .root = m.vec3_zero,
        .uv = m.vec2(0.5, 0.5),
        .distance = 1,
    };
    const radius = 0.12;
    const opt = stroke.Options{ .tool = .cut, .radius = radius, .guard = 0.014 };
    const result = try ball.apply(hit, opt);
    const size = live.maps.width;
    const float = @import("maps.zig").float;
    var expected: usize = 0;
    for (0..size) |row| for (0..size) |col| {
        const horizontal = (float(col) + 0.5) / float(size) - 0.5;
        const vertical = (float(row) + 0.5) / float(size) - 0.5;
        if (horizontal * horizontal + vertical * vertical <= radius * radius) {
            expected += 1;
            try equal(45, live.maps.pixels[0][row * size + col][3]);
        }
    };
    try equal(expected, result.changed);
    try equal(0, (try ball.apply(hit, opt)).changed);
}

// A plane facing the ray, partly hidden by another plane with its left edge at `edge`.
fn coveredPlane(ball: *Ball, edge: f32, height: f32) !*surface.Animal {
    var mesh: c.MeshRenderer = .{};
    mesh.setMesh("plane");
    try ball.world.setComponent(ball.id, c.MeshRenderer, mesh);
    try ball.world.setComponent(ball.id, c.Transform, .{
        .rotation = m.quatFromAxisAngle(vec(1, 0, 0), std.math.pi / 2.0),
        .scale = vec(0.1, 0.1, 0.1),
    });
    const live = try ball.animal();
    const mem = live.arena.allocator();
    const pair = try mem.alloc(surface.Part, 2);
    @memset(pair, live.parts[0]);
    const cover = &pair[1];
    cover.coated = false;
    cover.roots = try mem.alloc(m.Vec, 4);
    cover.projected = try mem.alloc(m.Vec, 4);
    cover.candidates = try mem.alloc(u32, 2);
    for (cover.roots, pair[0].roots) |*root, base| root.* = base + vec(0.5 + edge, 0, height);
    cover.world_min = vec(edge, -0.5, height - 0.001);
    cover.world_max = vec(1 + edge, 0.5, height + 0.001);
    live.parts = pair;
    return live;
}

test "Fur guard resolves a bare occluder's edge between nearby roots in the same depth cell" {
    var ball = try Ball.init();
    defer ball.deinit();
    // The near plane covers x >= 2 mm. The first two texel centres
    // are at 0.98 and 2.93 mm. The depth cell samples at 3.53 mm.
    const live = try coveredPlane(&ball, 0.002, 0.05);
    const hit = try ball.point();
    const result = try ball.apply(hit, .{ .tool = .cut, .radius = 0.12, .guard = 0.014 });
    try expect(result.changed > 0);
    const middle = live.maps.width * 256 + 256;
    try equal(45, live.maps.pixels[0][middle][3]);
    try equal(255, live.maps.pixels[0][middle + 1][3]);
}

test "Fur stencil reaches tips beyond a covering edge and leaves hidden neighbours alone" {
    var ball = try Ball.init();
    defer ball.deinit();
    const live = try coveredPlane(&ball, 0.002, 0.12);
    const part = &live.parts[0];
    // The tips lean left by 16 texels. Both roots are under the cover,
    // but their tips land on opposite sides of its edge.
    for (part.roots, 0..) |_, index| {
        _ = part.hair(index, live);
        part.curves[index].tip = vec(-0.03125 / 0.08, 0, 1);
    }
    const hit = try ball.point();
    const exposed = live.maps.width * 256 + 256 + 16;
    var ink = [_]u8{ 0, 0, 0, 255 };
    // A 144 mm stamp puts both tips in the same 4 mm cell.
    const stamp = stroke.Options{ .tool = .dye, .radius = 0.072, .stencil = .{ .width = 1, .height = 1, .rgba = &ink } };
    try expect((try ball.apply(hit, stamp)).changed > 0);
    try equal(0, live.maps.pixels[1][exposed][0]);
    try equal(255, live.maps.pixels[1][exposed + 1][0]);
}

test "Fur stencil reaches a visible bend between a covered root and tip" {
    var ball = try Ball.init();
    defer ball.deinit();
    const live = try coveredPlane(&ball, 0.002, 0.12);
    const hit = try ball.point();
    const part = &live.parts[0];
    // The middle bows left by 16 texels. At the next root to the right
    // even the widest part of the bend is behind the bare surface.
    for (part.roots, 0..) |_, index| {
        _ = part.hair(index, live);
        part.curves[index].half = vec(-0.03125 / 0.08, 0, 0.5);
        part.curves[index].tip = vec(0, 0, 1);
    }
    const exposed = live.maps.width * 256 + 256 + 16;
    var ink = [_]u8{ 0, 0, 0, 255 };
    const stamp = stroke.Options{ .tool = .dye, .radius = 0.072, .stencil = .{ .width = 1, .height = 1, .rgba = &ink } };
    _ = try ball.apply(hit, stamp);
    try equal(0, live.maps.pixels[1][exposed][0]);
    try equal(255, live.maps.pixels[1][exposed + 1][0]);
}

test "Fur stencil paints hair that was cut to nothing, also far from the origin" {
    var ink = [_]u8{ 0, 0, 0, 255 };
    for ([_]f32{ 0, 5000 }) |away| {
        var painted: [2]u32 = undefined;
        for ([_]f32{ 0, 0.0005 }, &painted) |guard, *count| {
            var ball = try Ball.init();
            defer ball.deinit();
            try ball.world.setComponent(ball.id, c.Transform, .{ .position = vec(away, 0, 0) });
            const live = try ball.animal();
            const hit = live.raycast(surface.Ray.init(vec(away, 0, 2), vec(0, 0, -4)), 3) orelse return error.NoHit;
            _ = try ball.apply(hit, .{ .tool = .cut, .radius = 0.3, .guard = guard });
            count.* = (try ball.apply(hit, .{ .tool = .dye, .radius = 0.1, .stencil = .{ .width = 1, .height = 1, .rgba = &ink } })).changed;
        }
        // Half a millimetre moves a few points over the edge of the picture.
        errdefer std.debug.print("\n{d} m away: {d} points bare, {d} with half a millimetre\n", .{ away, painted[0], painted[1] });
        try expect(painted[1] > 500);
        try expect(painted[0] * 100 >= painted[1] * 99);
    }
}

test "Fur stencil grid agrees with a look at every face, and a point looks at few of them" {
    var dice = std.Random.DefaultPrng.init(11);
    const random = dice.random();
    const radius = 0.3;
    // Small faces in no order, as many as a fine model has; and faces that all lie over one another.
    for ([_]usize{ 20000, 700 }, [_]f32{ 0.02, 0.8 }, [_]f32{ 0, 0.45 }, [_]usize{ 40, 700 }) |count, size, away, most| {
        var stamp: stroke.StampFaces = .{};
        defer stamp.deinit(alloc);
        for (0..count) |_| {
            var face: [3]m.Vec = undefined;
            const middle = vec((random.float(f32) * 2 - 1) * radius, (random.float(f32) * 2 - 1) * radius, away + random.float(f32));
            for (&face) |*corner| corner.* = middle + vec((random.float(f32) - 0.5) * size, (random.float(f32) - 0.5) * size, (random.float(f32) - 0.5) * size);
            try stamp.faces.append(alloc, face);
        }
        try stamp.sort(alloc, radius);
        // However they lie, the lists stay within a few megabytes.
        try expect(stamp.order.len <= 32 * count);
        for (stamp.cells[0 .. stamp.cells.len - 1], stamp.cells[1..]) |cell, next| try expect(next.first - cell.first <= most);
        var hidden: usize = 0;
        for (0..2000) |_| {
            const point = vec((random.float(f32) * 2 - 1) * radius, (random.float(f32) * 2 - 1) * radius, random.float(f32) * 0.6);
            const every = for (stamp.faces.items) |face| {
                if (stroke.inFront(face, point)) break true;
            } else false;
            try equal(every, stamp.hide(point));
            hidden += @intFromBool(every);
        }
        try expect(hidden > 400 and hidden < 1600);
    }
    // No face at all hides nothing.
    const none: stroke.StampFaces = .{};
    try expect(!none.hide(vec(0, 0, 1)));
}

test "Fur stencil grid stays small where every face of a large mesh lies over the whole picture" {
    var stamp: stroke.StampFaces = .{};
    defer stamp.deinit(alloc);
    // On its finest grid their lists would have 2^35 entries, which is nothing at all in the 32 bits a browser counts in.
    const count = 1 << 17;
    try stamp.faces.appendNTimes(alloc, .{ vec(-9, -9, 0), vec(9, -9, 0), vec(0, 9, 0) }, count);
    try stamp.sort(alloc, 0.3);
    try equal(@as(u32, 4), stamp.side);
    try equal(count * 16, stamp.order.len);
    try expect(stamp.hide(vec(0.1, -0.2, 0.1)) and !stamp.hide(vec(0.1, -0.2, -0.1)));
}

test "Fur short hair stands up and long hair does not, a blade still leaves it at the plane, and grown hair lies down again" {
    var ball = try Ball.init();
    defer ball.deinit();
    var mesh: c.MeshRenderer = .{};
    mesh.setMesh("plane");
    try ball.world.setComponent(ball.id, c.MeshRenderer, mesh);
    try ball.world.setComponent(ball.id, c.Transform, .{
        .rotation = m.quatFromAxisAngle(vec(1, 0, 0), std.math.pi / 2.0),
        .scale = vec(0.02, 0.02, 0.02),
    });
    const live = try ball.animal();
    const hit = try ball.point();
    const middle = (live.maps.width + 1) * (live.maps.width / 2);
    const shape = live.maps.pixels[0];
    // Comb it flat to one side first, out to the corners: a hair's curve comes from the vertices.
    for (0..6) |_| _ = try ball.apply(hit, .{ .tool = .brush, .radius = 0.6, .direction = vec(1, 0, 0) });
    const lies = leanOf(shape[middle]);
    try expect(lies > 0.8);
    _ = try ball.apply(hit, .{ .tool = .cut, .radius = 0.12, .guard = 0.016 });
    try equal(51, shape[middle][3]);
    try expect(stroke.leaning(0.016) < 0.7 and stroke.leaning(0.05) == 1);
    try std.testing.expectApproxEqAbs(lies * stroke.leaning(0.016), leanOf(shape[middle]), 0.03);
    for (0..8) |_| _ = try ball.apply(hit, .{ .tool = .grow, .radius = 0.12 });
    try equal(255, shape[middle][3]);
    try std.testing.expectApproxEqAbs(lies, leanOf(shape[middle]), 0.04);
    // Five centimetres are still long: they lie as before.
    _ = try ball.apply(hit, .{ .tool = .cut, .radius = 0.12, .guard = 0.05 });
    try std.testing.expectApproxEqAbs(lies, leanOf(shape[middle]), 0.04);

    // Two centimetres above the skin: whatever crosses is cut there, and what is
    // left ends there too, though it now stands steeper than before.
    const root = vec(0, 0, 0);
    _ = try ball.apply(hit, .{ .tool = .cut, .radius = 0.03, .guard = 0.002, .center = root + vec(0, 0, 0.02), .normal = vec(0, 0, 1) });
    const left = @import("maps.zig").float(shape[middle][3]) / 255 * 0.08;
    const angle = leanOf(shape[middle]) * std.math.pi / 2.0;
    try std.testing.expectApproxEqAbs(@as(f32, 0.02), left * (0.28 + 0.72 * @cos(angle)), 0.0012);
}

test "Fur scissors: what crosses the blade ends at it, and nothing beside, behind or too short changes" {
    var ball = try Ball.init();
    defer ball.deinit();
    var mesh: c.MeshRenderer = .{};
    mesh.setMesh("plane");
    try ball.world.setComponent(ball.id, c.MeshRenderer, mesh);
    try ball.world.setComponent(ball.id, c.Transform, .{
        .rotation = m.quatFromAxisAngle(vec(1, 0, 0), std.math.pi / 2.0),
        .scale = vec(0.02, 0.02, 0.02),
    });
    const live = try ball.animal();
    const hit = try ball.point();
    const float = @import("maps.zig").float;
    for (0..6) |_| _ = try ball.apply(hit, .{ .tool = .brush, .radius = 0.6, .direction = vec(1, 0, 0) });
    const reach = 0.72 * @sin(leanOf(live.maps.pixels[0][0]) * std.math.pi / 2.0) * 0.08;
    try expect(reach > 0.05);
    // The blade stands at x = 0.01, from y = -0.03 to 0.03, and all hair lies toward +x.
    const cut = stroke.Options{ .tool = .cut, .guard = 0.03, .center = vec(0.01, -0.03, 0.02), .end = vec(0.01, 0.03, 0.02), .normal = vec(0, 0, 1), .depth = 0.1 };
    try expect((try ball.apply(hit, cut)).changed > 0);
    const part = &live.parts[0];
    const size = live.maps.width;
    var at_edge: usize = 0;
    for (0..size) |row| for (0..size) |col| {
        const u = (float(col) + 0.5) / float(size);
        const v = (float(row) + 0.5) / float(size);
        // The plane's corners say where a texel lies.
        var x: f32 = 0;
        var y: f32 = 0;
        for (part.roots, 0..) |root, idx| {
            const corner = part.uv(idx);
            const share = (if (corner[0] > 0.5) u else 1 - u) * (if (corner[1] > 0.5) v else 1 - v);
            x += root[0] * share;
            y += root[1] * share;
        }
        const long = float(live.maps.pixels[0][row * size + col][3]) / 255 * 0.08;
        if (@abs(y) > 0.031 or x > 0.0105 or x + reach < 0.0095) {
            try equal(0.08, long);
        } else if (@abs(y) < 0.029 and x < 0.0095 and x + reach > 0.0105) {
            // Its tip lies on the line, but no hair gets shorter than the guard.
            const ends = x + reach * long / 0.08;
            if (long > 0.031) {
                try std.testing.expectApproxEqAbs(@as(f32, 0.01), ends, 0.0006);
                at_edge += 1;
            } else try expect(ends > 0.009);
        }
    };
    try expect(at_edge > 1000);
    try expect((try ball.apply(hit, cut)).changed * 50 < at_edge);
}

fn leanOf(pixel: [4]u8) f32 {
    const maps = @import("maps.zig");
    const lean = surface.scale(maps.unpack(pixel), 2) - m.vec3_one;
    return @sqrt(surface.dot(lean, lean));
}

test "Fur soft trim tapers to the rim and repeated strokes stop at the guard" {
    var ball = try Ball.init();
    defer ball.deinit();
    var mesh: c.MeshRenderer = .{};
    mesh.setMesh("plane");
    try ball.world.setComponent(ball.id, c.MeshRenderer, mesh);
    try ball.world.setComponent(ball.id, c.Transform, .{
        .rotation = m.quatFromAxisAngle(vec(1, 0, 0), std.math.pi / 2.0),
        .scale = vec(0.1, 0.1, 0.1),
    });
    const live = try ball.animal();
    const hit = try ball.point();
    const middle = (live.maps.width + 1) * (live.maps.width / 2);
    const shape = live.maps.pixels[0];
    var opt = stroke.Options{ .tool = .cut, .radius = 0.125, .guard = 0.014, .amount = 0 };
    try equal(0, (try ball.apply(hit, opt)).changed);
    opt.amount = 0.02;
    const first = try ball.apply(hit, opt);
    try expect(first.changed > 100 and first.count == 6);
    const float = @import("maps.zig").float;
    try expect(first.removed > 0 and first.removed < float(first.changed) * opt.amount.?);
    // 512 texels across a metre. The centre loses 63 whole steps out
    // of 255, half way loses fewer, and the rim loses none.
    try equal(192, shape[middle][3]);
    const halfway = middle + live.maps.width / 16;
    try expect(shape[halfway][3] > 192 and shape[halfway][3] < 255);
    try equal(255, shape[middle + live.maps.width / 8 - 1][3]);
    try equal(255, shape[middle + live.maps.width / 8][3]);
    _ = try ball.apply(hit, opt);
    try equal(129, shape[middle][3]);
    for (0..3) |_| _ = try ball.apply(hit, opt);
    try equal(45, shape[middle][3]);
    for (shape) |pixel| try expect(pixel[3] >= 45);
}

test "Fur cut with a fade leave a slope, and a second pass takes nothing more" {
    var ball = try Ball.init();
    defer ball.deinit();
    var mesh: c.MeshRenderer = .{};
    mesh.setMesh("plane");
    try ball.world.setComponent(ball.id, c.MeshRenderer, mesh);
    try ball.world.setComponent(ball.id, c.Transform, .{
        .rotation = m.quatFromAxisAngle(vec(1, 0, 0), std.math.pi / 2.0),
        .scale = vec(0.1, 0.1, 0.1),
    });
    const live = try ball.animal();
    const hit = try ball.point();
    const middle = (live.maps.width + 1) * (live.maps.width / 2);
    const shape = live.maps.pixels[0];
    const opt = stroke.Options{ .tool = .cut, .radius = 0.0625, .guard = 0.014, .fade = 0.0625 };
    try expect((try ball.apply(hit, opt)).changed > 100);
    // 512 texels across a metre: 32 to the rim of the head, 64 to the end of
    // the slope.
    for (0..32) |step| try equal(45, shape[middle + step][3]);
    var before: u8 = 45;
    for (32..64) |step| {
        try expect(shape[middle + step][3] >= before);
        before = shape[middle + step][3];
    }
    // Half way up: 14 mm and an eighth of the 66 that are left.
    try std.testing.expectApproxEqAbs(@as(f32, 71), @import("maps.zig").float(shape[middle + 48][3]), 3);
    try expect(before > 230);
    try equal(255, shape[middle + 65][3]);
    const digest = ball.digest();
    try equal(0, (try ball.apply(hit, opt)).changed);
    try equal(digest, ball.digest());
}

test "Fur wetness and dirt follow bent tips and scale both signs of strength by stencil alpha alone" {
    var ball = try Ball.init();
    defer ball.deinit();
    var mesh: c.MeshRenderer = .{};
    mesh.setMesh("plane");
    try ball.world.setComponent(ball.id, c.MeshRenderer, mesh);
    try ball.world.setComponent(ball.id, c.Transform, .{
        .rotation = m.quatFromAxisAngle(vec(1, 0, 0), std.math.pi / 2.0),
        .scale = vec(0.1, 0.1, 0.1),
    });
    try ball.world.setComponent(ball.id, c.Fur, .{ .length = 0.08, .gravity = 1, .clump = 0, .curl = 0 });
    const live = try ball.animal();
    const hit = try ball.point();
    // The tips hang 58 mm below their roots, more than a whole stamp.
    try expect(hit.root[1] - hit.point[1] > 0.05);
    var ink = [_]u8{ 0, 0, 0, 128, 255, 255, 255, 0 };
    var opt = stroke.Options{ .tool = .dye, .radius = 0.0234, .stencil = .{ .width = 2, .height = 1, .rgba = &ink }, .strength = 0.5 };
    const dyed = try ball.apply(hit, opt);
    try expect(dyed.changed > 100);
    for ([_]stroke.Tool{ .wet, .dirt }, 0..) |tool, channel| {
        opt.tool = tool;
        opt.strength = 0.5;
        try equal(dyed.changed, (try ball.apply(hit, opt)).changed);
        for (live.maps.pixels[1], live.maps.pixels[2]) |color, state| {
            try equal(@as(u8, if (color[0] == 191) 64 else 0), state[channel]);
            try equal(0, state[1 - channel]);
        }
        opt.strength = -0.25;
        try equal(dyed.changed, (try ball.apply(hit, opt)).changed);
        for (live.maps.pixels[1], live.maps.pixels[2]) |color, state| {
            try equal(@as(u8, if (color[0] == 191) 32 else 0), state[channel]);
        }
        try equal(dyed.changed, (try ball.apply(hit, opt)).changed);
    }
}

/// An arrow, half as strong in its shaft. Clear around it.
fn arrowInk() [4 * 16 * 16]u8 {
    var ink: [4 * 16 * 16]u8 = @splat(255);
    for (0..16) |y| for (0..16) |x| {
        const aside = @abs(@as(i32, @intCast(x * 2)) - 15);
        ink[(y * 16 + x) * 4 + 3] = if (y < 8) (if (aside <= y * 2) 255 else 0) else if (aside <= 5) 128 else 0;
    };
    return ink;
}

test "Fur stencil takes off again all the water and dirt that it laid on" {
    var ink = arrowInk();
    for ([_]stroke.Tool{ .wet, .dirt }, [_]stroke.Tool{ .dirt, .wet }) |tool, other| {
        for ([_]c.Fur{ .{ .length = 0.05, .gravity = 0.8 }, .{ .length = 0.03, .gravity = 0 } }) |coat| {
            for ([_]bool{ false, true }) |combed| {
                var ball = try Ball.init();
                defer ball.deinit();
                try ball.world.setComponent(ball.id, c.Fur, coat);
                const live = try ball.animal();
                const first = try ball.point();
                if (combed) _ = try ball.apply(first, .{ .tool = .brush, .direction = vec(1, 0.3, 0), .radius = 0.4 });
                // What lies there already stays.
                _ = try ball.apply(first, .{ .tool = other, .radius = 0.3, .strength = 0.4 });
                const hit = try ball.point();
                const found = try alloc.dupe([4]u8, live.maps.pixels[2]);
                defer alloc.free(found);
                var opt = stroke.Options{ .tool = tool, .radius = 0.13, .turn = 0.6, .stencil = .{ .width = 16, .height = 16, .rgba = &ink } };
                try expect((try ball.apply(hit, opt)).changed > 100);
                opt.strength = -1;
                _ = try ball.apply(hit, opt);
                var left: usize = 0;
                for (found, live.maps.pixels[2]) |then, now| left += @intFromBool(!std.meta.eql(then, now));
                errdefer std.debug.print("\n{s}, {d} m, combed {}: {d} texels are left\n", .{ @tagName(tool), coat.length, combed, left });
                try equal(0, left);
            }
        }
    }
}

test "Fur stencil dries no more than what it reaches on a wet coat and on a dry one" {
    var ink = arrowInk();
    var balls: [3]Ball = undefined;
    for (&balls) |*ball| ball.* = try Ball.init();
    defer for (&balls) |*ball| ball.deinit();
    for (&balls) |*ball| try ball.world.setComponent(ball.id, c.Fur, .{ .length = 0.05, .gravity = 0.8 });
    const hit = try balls[0].point();
    const dry = try balls[0].animal();
    const wet = try balls[1].animal();
    const dried = try balls[2].animal();
    for (balls[1..]) |*ball| _ = try ball.apply(hit, .{ .tool = .wet, .radius = 0.4 });
    const soaked = try alloc.dupe([4]u8, dried.maps.pixels[2]);
    defer alloc.free(soaked);
    var opt = stroke.Options{ .tool = .dirt, .radius = 0.13, .turn = 0.6, .stencil = .{ .width = 16, .height = 16, .rgba = &ink } };
    for (balls[0..2]) |*ball| try expect((try ball.apply(hit, opt)).changed > 100);
    opt.tool = .wet;
    opt.strength = -1;
    try expect((try balls[2].apply(hit, opt)).changed > 100);
    for (soaked, dried.maps.pixels[2], dry.maps.pixels[2], wet.maps.pixels[2]) |then, now, on_dry, on_wet| {
        try equal(then[0] > 0 and (on_dry[1] > 0 or on_wet[1] > 0), then[0] != now[0]);
    }
}

fn runStampScript(script: []const u8) !void {
    const support = @import("../scripting/test_support.zig");
    var library = Library.init(alloc);
    defer library.deinit();
    var harness: support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    library.setRoot(harness.root());
    harness.runtime.animation_library = &library;
    try harness.tmp.dir.createDirPath(std.testing.io, "assets");
    const red = [4]u8{ 255, 0, 0, 255 };
    const clear = [4]u8{ 0, 0, 0, 0 };
    for ([_][]const u8{ "assets/right.png", "assets/top.png" }, [_][4][4]u8{
        .{ clear, red, clear, red }, .{ red, red, clear, clear },
    }) |path, pixels| {
        const png = try @import("../image/png.zig").encodeRgba(alloc, 2, 2, std.mem.sliceAsBytes(&pixels));
        defer alloc.free(png);
        try harness.write(path, png);
    }
    try harness.write("scripts/stamp.lua", script);
    const id = try harness.spawnScript("Coat", "scripts/stamp.lua");
    var mesh: c.MeshRenderer = .{};
    mesh.setMesh("sphere");
    try harness.world.setComponent(id, c.MeshRenderer, mesh);
    try harness.world.setComponent(id, c.Fur, .{ .gravity = 0, .clump = 0, .curl = 0 });
    try harness.world.setComponent(id, c.Transform, .{});
    harness.runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();
}

test "Fur dye, wetness and dirt match a quarter turn of the stencil through Lua" {
    try runStampScript(
        \\function on_update(self)
        \\  local f = zigame.fur
        \\  local h = assert(f.raycast(self,{0,0,2},{0,0,-1}))
        \\  for _,tool in ipairs({f.dye,f.wet,f.dirt}) do
        \\    local function stamp(file, turn)
        \\      f.restore(self,"")
        \\      assert(tool(self,h,{stencil="assets/"..file..".png",radius=0.12,turn=turn})>0)
        \\      return f.snapshot(self)
        \\    end
        \\    local plain = stamp("right")
        \\    local turned = stamp("right",math.pi/2)
        \\    assert(plain ~= turned and turned == stamp("top"))
        \\    assert(plain == stamp("top",-math.pi/2))
        \\    assert(not pcall(stamp,"right",math.huge))
        \\    assert(f.restore(self,turned) and f.snapshot(self) == turned)
        \\    f.restore(self,"")
        \\    assert(tool(self,h,{radius=0.1,color={0,0,0}})>0)
        \\    local round = f.snapshot(self)
        \\    f.restore(self,"")
        \\    tool(self,h,{radius=0.1,color={0,0,0},turn=math.pi/2})
        \\    assert(f.snapshot(self)==round)
        \\  end
        \\end
    );
}

test "Fur depth limits separate tips of the same region along the ray from the hit" {
    try runStampScript(
        \\function on_update(self)
        \\  local f = zigame.fur
        \\  local h = assert(f.raycast(self,{0,0,2},{0,0,-1}))
        \\  for _,tool in ipairs({f.dye,f.wet,f.dirt}) do
        \\    local function stamp(near,far)
        \\      f.restore(self,"")
        \\      return tool(self,h,{stencil="assets/top.png",radius=0.12,region=0,depth_near=near,depth_far=far})
        \\    end
        \\    local all = stamp()
        \\    local front, back = stamp(nil,0.008), stamp(0.008)
        \\    assert(front > 0 and front < all and back > 0 and back < all)
        \\    assert(stamp(-0.03,-0.01) == 0 and f.snapshot(self) == "")
        \\    assert(not pcall(stamp,0.04,0.01))
        \\    assert(not pcall(stamp,0,math.huge))
        \\  end
        \\  assert(f.wet(self,h,{depth_far=0.04}) == 0)
        \\  assert(f.dye(self,h,{color={0,0,0},depth_far=0.04}) > 0)
        \\  h.point.z = h.point.z - 0.02
        \\  assert(f.dirt(self,h,{stencil="assets/top.png",depth_near=-0.03,depth_far=-0.01}) > 0)
        \\end
    );
}

test "Fur stencil stays in memory between strokes and is read again after it changes" {
    const support = @import("../scripting/test_support.zig");
    var library = Library.init(alloc);
    defer library.deinit();
    var harness: support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    library.setRoot(harness.root());
    harness.runtime.animation_library = &library;
    try harness.tmp.dir.createDirPath(std.testing.io, "assets");
    const png = try @import("../image/png.zig").encodeRgba(alloc, 1, 1, &.{ 255, 0, 0, 255 });
    defer alloc.free(png);
    try harness.write("assets/dot.png", png);
    try harness.write("scripts/stamp.lua",
        \\function on_update(self)
        \\  local h = assert(zigame.fur.raycast(self,{0,0,2},{0,0,-1}))
        \\  local ok, changed = pcall(zigame.fur.dirt,self,h,{stencil="assets/dot.png",strength=0.1})
        \\  self.state.step = (self.state.step or 0) + 1
        \\  if self.state.step < 3 then assert(ok and changed > 0) else assert(not ok) end
        \\end
    );
    const id = try harness.spawnScript("Coat", "scripts/stamp.lua");
    var mesh: c.MeshRenderer = .{};
    mesh.setMesh("sphere");
    try harness.world.setComponent(id, c.MeshRenderer, mesh);
    try harness.world.setComponent(id, c.Fur, .{});
    try harness.world.setComponent(id, c.Transform, .{});
    harness.runtime.update(1.0 / 60.0);
    try harness.tmp.dir.deleteFile(std.testing.io, "assets/dot.png");
    harness.runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();
    library.invalidate("assets/dot.png");
    harness.runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();
}

test "Fur refuses a stencil that is no picture and numbers that are none, and the coat stays as it was" {
    const support = @import("../scripting/test_support.zig");
    var library = Library.init(alloc);
    defer library.deinit();
    var harness: support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    library.setRoot(harness.root());
    harness.runtime.animation_library = &library;
    try harness.tmp.dir.createDirPath(std.testing.io, "assets");
    const png = @import("../image/png.zig");
    const red: [5][4]u8 = @splat(.{ 200, 40, 60, 255 });
    const line = try png.encodeRgba(alloc, 5, 1, std.mem.sliceAsBytes(&red));
    defer alloc.free(line);
    try harness.write("assets/line.png", line);
    try harness.write("assets/cut.png", line[0 .. line.len / 2]);
    try harness.write("assets/none.png", "");
    try harness.write("assets/words.png", "This is no picture.");
    // The header says 60000 by 60000 pixels.
    var huge = try alloc.dupe(u8, line);
    defer alloc.free(huge);
    std.mem.writeInt(u32, huge[16..20], 60000, .big);
    std.mem.writeInt(u32, huge[20..24], 60000, .big);
    try harness.write("assets/huge.png", huge);
    try harness.write("scripts/stamp.lua",
        \\function on_update(self)
        \\  local f = zigame.fur
        \\  local h = assert(f.raycast(self,{0,0,2},{0,0,-1}))
        \\  for _,tool in ipairs({f.dye,f.wet,f.dirt}) do
        \\    local function stamp(options) return pcall(tool,self,h,options) end
        \\    for _,file in ipairs({"cut","none","words","huge","missing","../../secret","con/../../up"}) do
        \\      assert(not stamp({stencil="assets/"..file..".png"}), file)
        \\    end
        \\    for kind,value in pairs({number=7,table={},boolean=false,["function"]=print,longer=("a"):rep(300)}) do
        \\      local ok, why = stamp({stencil=value})
        \\      assert(not ok and why:find("stencil") and why:find(kind), why)
        \\    end
        \\    for _,name in ipairs({"turn","depth_near","depth_far","strength","radius"}) do
        \\      for _,value in ipairs({0/0,math.huge,-math.huge}) do
        \\        assert(not stamp({stencil="assets/line.png",[name]=value}), name)
        \\      end
        \\    end
        \\    assert(not stamp({stencil="assets/line.png",depth_near=1,depth_far=-1}))
        \\    assert(f.snapshot(self) == "")
        \\    for _,turn in ipairs({1e6,-1e30,3e38}) do
        \\      local ok, changed = stamp({stencil="assets/line.png",turn=turn})
        \\      assert(ok and changed > 0, turn)
        \\      f.restore(self,"")
        \\    end
        \\  end
        \\end
    );
    const id = try harness.spawnScript("Coat", "scripts/stamp.lua");
    var mesh: c.MeshRenderer = .{};
    mesh.setMesh("sphere");
    try harness.world.setComponent(id, c.MeshRenderer, mesh);
    try harness.world.setComponent(id, c.Fur, .{});
    try harness.world.setComponent(id, c.Transform, .{});
    harness.runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();
}

test "Fur strokes leave the same bytes on every machine" {
    var made: [3]u64 = undefined;
    var ink: [4 * 7 * 5]u8 = undefined;
    for (&ink, 0..) |*byte, i| byte.* = @truncate(i * 37 + 11);
    for ([_]stroke.Options{
        .{ .tool = .dye, .radius = 0.11, .turn = 0.7, .stencil = .{ .width = 7, .height = 5, .rgba = &ink } },
        .{ .tool = .dirt, .radius = 0.09, .turn = -2.1, .strength = 0.6, .depth_near = -0.02, .depth_far = 0.03, .stencil = .{ .width = 7, .height = 5, .rgba = &ink } },
        .{ .tool = .cut, .radius = 0.05, .center = vec(0, 0.01, 0.54), .normal = vec(0, 0.6, 0.8) },
    }, &made) |options, *digest| {
        var ball = try Ball.init();
        defer ball.deinit();
        try ball.world.setComponent(ball.id, c.Fur, .{ .length = 0.08, .gravity = 0.6, .clump = 0.7, .curl = 0.4, .wind = vec(0.3, 0.1, 0) });
        try expect((try ball.apply(try ball.point(), options)).changed > 100);
        digest.* = ball.digest();
    }
    errdefer std.debug.print("\nthe strokes give 0x{x}, 0x{x}, 0x{x}\n", .{ made[0], made[1], made[2] });
    try equal([3]u64{ 0x2695a479a77c2ee8, 0xdb7719738a0eecea, 0x05f423db262458ed }, made);
}
