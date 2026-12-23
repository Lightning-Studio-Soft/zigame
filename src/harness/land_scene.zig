//! **The land** (docs/RENDERING.md → "What grows on the ground"): a generated
//! landscape eight kilometres across, forest, rocks and bushes grown on it by
//! rule, and a camera that flies low between its hills. Tens of thousands of
//! still things stand around the eye, more behind each hill than before it, and
//! none is an entity: a frame must not pay for one because it is there.
//!
//! The door is `zig build fixtures -- --land <project> [--side N]`. The ground
//! is `terrain/landscape.zig`'s, the same on every machine.
const std = @import("std");
const jobs = @import("../util/jobs.zig");
const landscape = @import("../terrain/landscape.zig");

const Allocator = std.mem.Allocator;

/// What to generate.
pub const Spec = struct {
    /// Samples along each side of the map; the largest is a metre from one to
    /// the next.
    side: u32 = 8193,
};

/// Where the scene goes, project-relative.
pub const scene_path = "scenes/land.json";
/// The ground, two bytes a sample.
pub const map_path = "assets/land.r16";
/// The script the camera flies by.
pub const script_path = "scripts/land_flight.lua";

/// Round the middle of the map at a hundred kilometres an hour, twelve metres
/// over what is ahead.
pub const script_source =
    \\-- scripts/land_flight.lua -- written by the land fixture (src/harness/land_scene.zig).
    \\local radius = 1500
    \\
    \\function on_start(self)
    \\  self.state.along = 0.6
    \\end
    \\
    \\function on_update(self, dt)
    \\  local s = self.state
    \\  s.along = s.along + dt * 28 / radius
    \\  local floor = 0
    \\  for step = 0, 3 do
    \\    local there = s.along + step * 25 / radius
    \\    floor = math.max(floor, zigame.terrain.height(math.sin(there) * radius, math.cos(there) * radius) or 0)
    \\  end
    \\  s.height = s.height and s.height + (floor + 12 - s.height) * math.min(dt * 1.2, 1) or floor + 12
    \\  local yaw, pitch = (s.along - math.pi / 2) / 2, -0.03
    \\  self:set("Transform", {
    \\    position = { x = math.sin(s.along) * radius, y = s.height, z = math.cos(s.along) * radius },
    \\    rotation = {
    \\      x = math.cos(yaw) * math.sin(pitch), y = math.sin(yaw) * math.cos(pitch),
    \\      z = -math.sin(yaw) * math.sin(pitch), w = math.cos(yaw) * math.cos(pitch),
    \\    },
    \\  })
    \\end
    \\
;

/// The scene file's text.
pub const scene_source =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[847,224,1238],"rotation":[-0.02653,-0.46635,-0.014,0.8841]},"Camera":{"mode":"perspective","fov":60,"near":0.1,"far":9000,"active":true},"Script":{"path":"
++ script_path ++
    \\","enabled":true}}},
    \\{"id":1,"name":"Sun","parent":null,"components":{"Transform":{"position":[0,10,0],"rotation":[-0.19015,0.57046,0.14011,0.78663]},"Light":{"kind":"directional","color":[1,0.86,0.68,1],"intensity":4.2,"cast_shadows":true,"shadow_cascades":3,"shadow_distance":300}}},
    \\{"id":2,"name":"Air","parent":null,"components":{"Environment":{"sky":"gradient","zenith_color":[0.05,0.15,0.42,1],"horizon_color":[0.52,0.60,0.68,1],"ambient_intensity":0.55,"fog":"exponential","fog_color":[0.52,0.60,0.68,1],"fog_density":0.00014}}},
    \\{"id":3,"name":"Land","parent":null,"components":{"Transform":{"position":[0,0,0]},
    \\"Terrain":{"heightmap":"land.r16","size":8192,"height":900,"material":"#4a6630"},
    \\"TerrainMaterials":{"materials":[{"material":"#6d675c","slope_min":32,"slope_blend":8},{"material":"#eef0f2","height_min":560,"height_blend":60,"slope_max":50}]},
    \\"TerrainScatter":{"rules":[
    \\{"mesh":"cone","material":"#1e4420","density":0.03,"spacing":3.5,"slope_max":36,"height_max":540,"scale":[2.6,8,2.6],"scale_jitter":0.35,"seed":1,"draw_distance":1200},
    \\{"mesh":"sphere","material":"#7a7266","density":0.02,"spacing":2.5,"slope_max":65,"scale":[1.3,0.8,1.1],"scale_jitter":0.5,"sink":0.1,"tilt":1,"seed":2,"draw_distance":500},
    \\{"mesh":"cone","material":"#4c7a2c","density":0.5,"spacing":0.8,"slope_max":30,"height_max":520,"scale":[0.5,0.6,0.5],"scale_jitter":0.4,"seed":3,"draw_distance":120,"cast_shadows":false}]}}}
    \\]}
    \\
;

/// The samples of the ground, `side` rows of `side`. Caller frees.
pub fn samples(io: std.Io, allocator: Allocator, side: u32) ![]u16 {
    const out = try allocator.alloc(u16, @as(usize, side) * side);
    errdefer allocator.free(out);
    var pool = try jobs.Pool.init(allocator, io, jobs.defaultThreadCount());
    defer pool.deinit();
    var rows = Rows{ .out = out, .side = side };
    pool.run(side, jobs.partitionsFor(side, 16), &rows, Rows.fill);
    return out;
}

const Rows = struct {
    out: []u16,
    side: u32,

    fn fill(self: *Rows, _: u32, first: usize, last: usize) void {
        landscape.fillRows(self.out, self.side, first, last, .{});
    }
};

/// Write the scene, its ground and its camera's script into the project at
/// `root` (which must exist: `zigame new` it first). Answers how many bytes
/// they are.
pub fn writeProject(io: std.Io, allocator: Allocator, root: []const u8, spec: Spec) !u64 {
    const ground = try samples(io, allocator, spec.side);
    defer allocator.free(ground);
    for (ground) |*sample| sample.* = std.mem.nativeToLittle(u16, sample.*);
    var directory = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer directory.close(io);
    var written: u64 = 0;
    for ([_][]const u8{ scene_path, script_path, map_path }, [_][]const u8{ scene_source, script_source, std.mem.sliceAsBytes(ground) }) |path, bytes| {
        try directory.createDirPath(io, std.fs.path.dirname(path).?);
        try directory.writeFile(io, .{ .sub_path = path, .data = bytes });
        written += bytes.len;
    }
    return written;
}

test {
    _ = @import("land_scene_tests.zig");
}
