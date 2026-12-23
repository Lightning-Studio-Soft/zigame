//! A flat game, made by code: a level of pixel-art bricks that scrolls by, hills
//! behind it that scroll slower, a robot who walks through it, coins that spin and
//! a puff of smoke that rises and fades. A texel is three pixels of the picture
//! wide and nothing has a surface. For the tests of the render scale and of what
//! rebuilds the picture (docs/RENDERING.md → "Render scale"). Not a test file itself.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const png = @import("../image/png.zig");

const allocator = std.testing.allocator;

pub const width: u32 = 384;
pub const height: u32 = 216;
pub const pixel_count = width * height;

/// How many pixels of the picture a texel is wide.
const texel = 3;
const metres_per_pixel: f32 = 4.0 / @as(f32, @floatFromInt(height));
const tile = 16 * texel * metres_per_pixel;

/// What the game does.
pub const Options = struct {
    /// How many pixels the level goes by each frame.
    speed: f32 = 0,
    /// Hills, a hero, coins and smoke, besides the bricks.
    alive: bool = false,
    /// How many pixels the hero walks each frame, of the level's.
    pace: f32 = 2,
    post: components.PostProcess = .{},
};

pub const Flat = struct {
    world: World,
    tmp: std.testing.TmpDir,
    root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    root_len: usize = 0,
    options: Options,
    frame: u32 = 0,
    hills: Entity = undefined,
    hero: Entity = undefined,
    smoke: Entity = undefined,
    coins: [3]Entity = undefined,

    pub fn init(options: Options) !Flat {
        var flat = Flat{ .world = World.init(allocator), .tmp = std.testing.tmpDir(.{}), .options = options };
        errdefer flat.deinit();
        flat.root_len = try flat.tmp.dir.realPath(std.testing.io, &flat.root_buffer);
        try flat.tmp.dir.createDirPath(std.testing.io, "assets");
        try flat.writeAssets();
        const world = &flat.world;
        const eye = try world.createNamedEntity("Camera");
        try world.setComponent(eye, components.CameraComponent, .{ .active = true });
        try world.setComponent(eye, components.PostProcess, options.post);
        for (0..14) |column| {
            for (0..5) |row| {
                if (row > 1 and (column * 7 + row * 3) % 5 < 3) continue;
                var name: [24]u8 = undefined;
                const cell = try world.createNamedEntity(try std.fmt.bufPrint(&name, "Tile {d} {d}", .{ column, row }));
                try world.setComponent(cell, Transform, .{ .position = math.vec3((@as(f32, @floatFromInt(column)) - 4) * tile, (@as(f32, @floatFromInt(row)) - 2) * tile, 0) });
                try flat.dress(cell, "assets/bricks.png", 16, 16, 1, 1);
            }
        }
        if (options.alive) {
            flat.hills = try world.createNamedEntity("Hills");
            var map = components.Tilemap{ .tile_size = math.vec2(16, 16), .columns = 3, .cell_size = math.vec2(tile, tile), .width = 20, .height = 5, .layer = -1, .filter = .nearest };
            map.setTileset("assets/hills.png");
            map.setMap("assets/hills.tiles.txt");
            try world.setComponent(flat.hills, components.Tilemap, map);
            flat.hero = try world.createNamedEntity("Hero");
            try flat.dress(flat.hero, "assets/hero.png", hero_wide, hero_high, 2, 2);
            for (&flat.coins, 0..) |*coin, index| {
                var name: [16]u8 = undefined;
                coin.* = try world.createNamedEntity(try std.fmt.bufPrint(&name, "Coin {d}", .{index}));
                try flat.dress(coin.*, "assets/coin.png", 8, 8, 4, 1);
                try world.setComponent(coin.*, Transform, .{ .position = math.vec3((@as(f32, @floatFromInt(index)) * 1.5 - 1.5) * tile, 1.6, 0) });
            }
            flat.smoke = try world.createNamedEntity("Smoke");
            try flat.dress(flat.smoke, "assets/smoke.png", 16, 16, 1, 3);
        }
        flat.place();
        return flat;
    }

    pub fn deinit(self: *Flat) void {
        self.world.deinit();
        self.tmp.cleanup();
    }

    /// A renderer that finds the game's files and films it: each picture goes on
    /// from the one before.
    pub fn renderer(self: *const Flat, device: *headless.HeadlessDevice) world_renderer.WorldRenderer {
        var made = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        made.setAssetRoot(self.root_buffer[0..self.root_len]);
        made.film = true;
        return made;
    }

    /// Move everything on by a frame.
    pub fn step(self: *Flat) void {
        self.frame += 1;
        self.place();
    }

    /// Straight at the level, as far along as it has scrolled.
    pub fn camera(self: *const Flat) world_renderer.EntityCamera {
        const along = self.pixels(self.options.speed);
        var view = world_renderer.EntityCamera.lookingAt(math.vec3(along, 0, 5), math.vec3(along, 0, 0));
        view.mode = .orthographic;
        view.ortho_size = 2;
        return view;
    }

    /// One frame of the game as it is, as `settings` ask for it.
    pub fn draw(self: *const Flat, through: *world_renderer.WorldRenderer, device: *headless.HeadlessDevice, settings: rendering_settings.Settings) ![]u8 {
        return headless.renderToPixelsWithSettings(allocator, through, device.instance, &self.world, self.camera().camera(), width, height, @as(f32, @floatFromInt(self.frame)) / 60.0, null, settings);
    }

    /// The frame as it is with `side` times `side` samples a pixel, averaged as
    /// light: what a picture of a level between two pixels should be.
    pub fn truth(self: *const Flat, through: *world_renderer.WorldRenderer, device: *headless.HeadlessDevice, side: u32) ![]u8 {
        var light: [256]f32 = undefined;
        for (&light, 0..) |*value, code| value.* = std.math.pow(f32, @as(f32, @floatFromInt(code)) / 255.0, 2.2);
        const samples = try headless.renderToPixelsWithSettings(allocator, through, device.instance, &self.world, self.camera().camera(), width * side, height * side, @as(f32, @floatFromInt(self.frame)) / 60.0, null, .{});
        defer allocator.free(samples);
        const picture = try allocator.alloc(u8, pixel_count * 4);
        const share = 1.0 / @as(f32, @floatFromInt(side * side));
        for (0..height) |row| for (0..width) |column| for (0..4) |channel| {
            var sum: f32 = 0;
            for (0..side) |down| for (0..side) |along| {
                sum += light[samples[((row * side + down) * width * side + column * side + along) * 4 + channel]];
            };
            picture[(row * width + column) * 4 + channel] = @round(std.math.pow(f32, sum * share, 1.0 / 2.2) * 255.0);
        };
        return picture;
    }

    /// The pixels within two of the hero.
    pub fn heroMask(self: *const Flat) ![]bool {
        const mask = try allocator.alloc(bool, pixel_count);
        const seen = (self.heroPlace() - self.camera().position()) / math.splat3(metres_per_pixel);
        const middle = [2]f32{ @as(f32, @floatFromInt(width)) / 2 + seen[0], @as(f32, @floatFromInt(height)) / 2 - seen[1] };
        for (mask, 0..) |*is, pixel| {
            const across = @as(f32, @floatFromInt(pixel % width)) + 0.5 - middle[0];
            const down = @as(f32, @floatFromInt(pixel / width)) + 0.5 - middle[1];
            is.* = @abs(across) < hero_wide * texel / 2 + 2 and @abs(down) < hero_high * texel / 2 + 2;
        }
        return mask;
    }

    /// `a_frame` pixels a frame, in metres, so far.
    fn pixels(self: *const Flat, a_frame: f32) f32 {
        return @as(f32, @floatFromInt(self.frame)) * a_frame * metres_per_pixel;
    }

    fn heroPlace(self: *const Flat) math.Vec {
        return math.vec3(self.pixels(self.options.pace) - 0.4, -0.5 * tile + hero_high * texel * metres_per_pixel / 2, 0);
    }

    /// Put everything that moves where this frame has it.
    fn place(self: *Flat) void {
        if (!self.options.alive) return;
        const world = &self.world;
        // Half as fast as the level: seen from the camera they go by at half its speed.
        world.setComponent(self.hills, Transform, .{ .position = math.vec3(self.pixels(self.options.speed) * 0.5 - 6 * tile, -2.5 * tile, -1) }) catch unreachable;
        world.setComponent(self.hero, Transform, .{ .position = self.heroPlace() }) catch unreachable;
        world.getComponentMut(self.hero, components.Sprite).?.frame = self.frame / 8 % 2;
        for (self.coins) |coin| world.getComponentMut(coin, components.Sprite).?.frame = self.frame / 6 % 4;
        const age = @as(f32, @floatFromInt(self.frame % 60)) / 60.0;
        world.setComponent(self.smoke, Transform, .{ .position = math.vec3(2.4, age * 0.8 - 0.4, 0), .scale = math.splat3(1 + age) }) catch unreachable;
        world.getComponentMut(self.smoke, components.Sprite).?.color[3] = 0.9 * (1 - age);
    }

    /// Give `entity` a picture from a sheet of `frames` cells side by side, each
    /// `wide` by `high` texels.
    fn dress(self: *Flat, entity: Entity, path: []const u8, wide: f32, high: f32, frames: f32, layer: i32) !void {
        var sprite = components.Sprite{ .size = math.vec2(wide * texel * metres_per_pixel, high * texel * metres_per_pixel), .frames = math.vec2(frames, 1), .layer = layer, .filter = .nearest };
        sprite.setTexture(path);
        try self.world.setComponent(entity, components.Sprite, sprite);
        if (self.world.getComponent(entity, Transform) == null) try self.world.setComponent(entity, Transform, .{});
    }

    fn writeAssets(self: *Flat) !void {
        var random = std.Random.DefaultPrng.init(11);
        const noise = random.random();
        var bricks = Sheet(16, 16){};
        for (0..16) |row| for (0..16) |column| {
            const joint = row % 5 == 4 or (column + (row / 5) * 4) % 8 == 7;
            const shade: u8 = if (joint) 40 else 150 + noise.int(u8) % 90;
            bricks.set(column, row, .{ shade, shade / 2 + 40, 60, 255 });
        };
        try bricks.write(self.tmp.dir, "assets/bricks.png");

        // Sky with a star, a slope, and the hill below it.
        var hills = Sheet(48, 16){};
        for (0..16) |row| for (0..48) |column| {
            const sky = [4]u8{ 70, 110 + @as(u8, @intCast(row)), 180, 255 };
            const hill = [4]u8{ 40, 90 + noise.int(u8) % 14, 60, 255 };
            const below = column >= 32 or (column >= 16 and column - 16 + row >= 16);
            hills.set(column, row, if (below) hill else sky);
        };
        hills.set(5, 6, .{ 240, 240, 220, 255 });
        try hills.write(self.tmp.dir, "assets/hills.png");
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/hills.tiles.txt", .data = "0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0\n" ++
            "0,0,1,0,0,0,1,0,0,1,0,0,1,0,0,0,1,0,0,0\n" ++ "0,1,2,0,1,1,2,0,1,2,0,1,2,0,1,1,2,0,0,1\n" ++ "1,2,2,1,2,2,2,1,2,2,1,2,2,1,2,2,2,1,1,2\n" ++ "2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2\n" });

        var hero = Sheet(hero_wide * 2, hero_high){};
        for (hero_art, 0..) |picture, step_index| for (picture, 0..) |line, row| for (line, 0..) |letter, column| {
            hero.set(step_index * hero_wide + column, row, switch (letter) {
                'g' => .{ 110, 145, 155, 255 },
                'o' => .{ 235, 130, 40, 255 },
                'k' => .{ 25, 20, 30, 255 },
                'y' => .{ 250, 210, 90, 255 },
                'w' => .{ 200, 250, 255, 255 },
                else => .{ 0, 0, 0, 0 },
            });
        };
        try hero.write(self.tmp.dir, "assets/hero.png");

        var coin = Sheet(32, 8){};
        for ([_]f32{ 3.5, 2.5, 0.9, 2.5 }, 0..) |half, turn| for (0..8) |row| for (0..8) |column| {
            const across = (@as(f32, @floatFromInt(column)) - 3.5) / half;
            const down = (@as(f32, @floatFromInt(row)) - 3.5) / 3.8;
            const away = across * across + down * down;
            if (away < 1) coin.set(turn * 8 + column, row, if (away < 0.35) .{ 255, 245, 160, 255 } else .{ 230, 170, 30, 255 });
        };
        try coin.write(self.tmp.dir, "assets/coin.png");

        var smoke = Sheet(16, 16){};
        for (0..16) |row| for (0..16) |column| {
            const across = (@as(f32, @floatFromInt(column)) - 7.5) / 8;
            const down = (@as(f32, @floatFromInt(row)) - 7.5) / 8;
            const thick = std.math.clamp(1.1 - @sqrt(across * across + down * down) * 1.2, 0, 1);
            smoke.set(column, row, .{ 225, 225, 230, @trunc(thick * 210) });
        };
        try smoke.write(self.tmp.dir, "assets/smoke.png");
    }
};

const hero_wide = 12;
const hero_high = 16;

/// The hero, a small robot, in its two steps.
const hero_art = [2][hero_high]*const [hero_wide:0]u8{
    .{ "........w...", ".......k....", "..gggggggg..", ".gggggggggg.", ".gkkkkkkkkg.", ".gkwwkkwwkg.", ".gkwwkkwwkg.", ".gkkkkkkkkg.", ".gggggggggg.", "...oooooo...", ".ggoyyyyogg.", ".g.oykkyo.g.", ".g.oyyyyo.g.", "...oooooo...", "...kk..kk...", "..kkk..kkk.." },
    .{ "............", "...w........", "....k.......", "..gggggggg..", ".gggggggggg.", ".gkkkkkkkkg.", ".gkwwkkwwkg.", ".gkwwkkwwkg.", ".gkkkkkkkkg.", ".gggggggggg.", "...oooooogg.", "..goyyyyo.g.", ".g.oykkyo...", ".g.oooooo...", "....kkkk....", "....kkkkk..." },
};

/// A picture of `wide` by `high` texels, see-through at first.
fn Sheet(comptime wide: usize, comptime high: usize) type {
    return struct {
        texels: [wide * high * 4]u8 = @splat(0),

        const Self = @This();

        fn set(self: *Self, column: usize, row: usize, color: [4]u8) void {
            self.texels[(row * wide + column) * 4 ..][0..4].* = color;
        }

        fn write(self: *const Self, folder: std.Io.Dir, path: []const u8) !void {
            const file = try png.encodeRgba(allocator, wide, high, &self.texels);
            defer allocator.free(file);
            try folder.writeFile(std.testing.io, .{ .sub_path = path, .data = file });
        }
    };
}
