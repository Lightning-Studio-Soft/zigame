//! **Games older versions of zigame made**, frozen (docs/TESTING.md -> "The
//! museum"): `<version>/<game>/` is a project as that version wrote it, with a
//! `play.replay` that version recorded: its inputs, and its state digest every
//! 30 frames. `src/ops/museum_tests.zig` opens and replays every one.
//!
//! A folder here never changes after its release, so each carries the hash of
//! its files. Listed in code so that a new game is a compile input of the
//! test binary and runs the tests again.
pub const Game = struct {
    version: []const u8,
    name: []const u8,
    /// `museum_tests.zig` computes it, and prints it for a game that differs.
    hash: u64,
};

pub const games = [_]Game{
    .{ .version = "1.0.0", .name = "afterimage", .hash = 0xe74c280c583d81ed },
    .{ .version = "1.0.0", .name = "empty", .hash = 0xb63b18f692c91f53 },
    .{ .version = "1.0.0", .name = "every_component", .hash = 0xfce41dab436dcaaa },
    .{ .version = "1.0.0", .name = "knockabout", .hash = 0xaddfd017dc96045b },
    .{ .version = "1.0.0", .name = "mushroom_forest", .hash = 0x0dbbc125732658fd },
    .{ .version = "1.0.0", .name = "platformer", .hash = 0x667cabbeb0950ee7 },
    .{ .version = "1.0.0", .name = "platformer_game", .hash = 0x14cabf54f8aac021 },
    .{ .version = "1.0.0", .name = "sandbox3d", .hash = 0x46dbd74e120c4576 },
    .{ .version = "1.0.0", .name = "seedworld", .hash = 0x05d8f3634ac5fc3b },
    .{ .version = "1.0.0", .name = "sky_climb", .hash = 0xaac71d7c90cdcb6c },
    .{ .version = "1.0.0", .name = "spawner_old", .hash = 0x8e7bc2f315582196 },
    .{ .version = "1.0.0", .name = "swarmfall", .hash = 0x54645fc7a1a2419e },
    .{ .version = "1.0.0", .name = "top_down_2d", .hash = 0x81f337bd76209bb8 },
    .{ .version = "1.0.0", .name = "top_down_2d_paused", .hash = 0xd19f0e93f862aa5f },
};
