/// Example game — minimal starter template.
/// Just implement init/update/deinit. The engine handles the rest.
const std = @import("std");
const zigame = @import("zigame");

const World = zigame.ecs.World;
const Transform = zigame.Transform;

/// Route `std.log` through the ops ring buffer (the `logs` tool and the preview's
/// log drawer) as well as stderr. `std_options` must live in the executable's root file.
pub const std_options: std.Options = .{ .logFn = zigame.ops.log_buffer.logFn };

pub const Game = struct {
    world: World,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) !Game {
        var world = World.init(allocator);

        // Spawn a player entity with a transform
        const player = try world.createEntity();
        try world.setComponent(player, Transform, Transform.ident);
        try world.setComponent(player, zigame.components.Tag, zigame.components.Tag.init("Player"));

        std.log.info("Game initialized — spawned player entity {}", .{player});
        return .{ .world = world, .allocator = allocator };
    }

    pub fn update(self: *Game, dt: f32) !void {
        _ = self;
        _ = dt;
        // Game logic goes here
    }

    pub fn render(self: *Game) !void {
        _ = self;
        // Draw calls go here
    }

    pub fn deinit(self: *Game) void {
        self.world.deinit();
    }
};

/// Entry point — the engine runs your Game inside the editor on the project in
/// the current directory (`zigame new` creates one).
pub fn main() !void {
    try zigame.game.run(Game);
}
