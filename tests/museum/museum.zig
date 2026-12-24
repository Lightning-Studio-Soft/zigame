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
    .{ .version = "1.0.0", .name = "own_shaders", .hash = 0xfe97edbdda71b825 },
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

/// **Files the games above have none of**, each as that version's own program
/// wrote it (`files/<version>/`): a saved game, a player's progress and the
/// like. `src/ops/old_files_tests.zig` reads every one with today's readers.
///
/// `keys/` and `gained/` are small projects of their own, each with a player's
/// save and what 1.0.0 made of the game when it loaded it: rows that carry no
/// key, and a variable the save is older than (`src/ops/behaviour_ops_tests.zig`).
/// `coins/` is the first version of a game with a player's save, for its next
/// one to bring forward (`src/ops/save_on_load_tests.zig`).
pub const File = struct {
    version: []const u8,
    name: []const u8,
    /// `old_files_tests.zig` computes it, and prints it for a file that differs.
    hash: u64,
};

pub const files = [_]File{
    .{ .version = "1.0.0", .name = "baseline.json", .hash = 0xe3c22a37d1543326 },
    .{ .version = "1.0.0", .name = "coins/project.json", .hash = 0xc0ca1f71a198513e },
    .{ .version = "1.0.0", .name = "coins/saves/one.json", .hash = 0xda71ab9a34f14d20 },
    .{ .version = "1.0.0", .name = "coins/scenes/main.json", .hash = 0xef0f70b12a2229db },
    .{ .version = "1.0.0", .name = "coins/scripts/hero.lua", .hash = 0x75019eac427535ab },
    .{ .version = "1.0.0", .name = "gained/project.json", .hash = 0x819068077e36a77b },
    .{ .version = "1.0.0", .name = "gained/saves/after.json", .hash = 0x0b0bda363010d8ad },
    .{ .version = "1.0.0", .name = "gained/saves/before.json", .hash = 0x3decf46c845f8512 },
    .{ .version = "1.0.0", .name = "gained/scenes/main.json", .hash = 0xff0333c108285ca8 },
    .{ .version = "1.0.0", .name = "gained/scripts/loader.lua", .hash = 0xf34d65be0dd69a8e },
    .{ .version = "1.0.0", .name = "keys/project.json", .hash = 0xb3f9d80208511dd8 },
    .{ .version = "1.0.0", .name = "keys/saves/after.json", .hash = 0xb0eb64a0c0254190 },
    .{ .version = "1.0.0", .name = "keys/saves/before.json", .hash = 0x4cb44b37a16449f7 },
    .{ .version = "1.0.0", .name = "keys/scenes/main.json", .hash = 0x746cda640b286722 },
    .{ .version = "1.0.0", .name = "keys/scripts/loader.lua", .hash = 0xd31806bb5ba187e1 },
    .{ .version = "1.0.0", .name = "model.gltf.import.json", .hash = 0x78a60759e32f44f1 },
    .{ .version = "1.0.0", .name = "progress.json", .hash = 0x95b2076f7a9623a3 },
    .{ .version = "1.0.0", .name = "save.json", .hash = 0xb14945155e6c062f },
    .{ .version = "1.0.0", .name = "snapshot.json", .hash = 0xde1d94d1639e0506 },
    .{ .version = "1.0.0", .name = "tripo_budget.json", .hash = 0xda593088c65ebb07 },
    .{ .version = "1.0.0", .name = "tripo_job.json", .hash = 0xfecfe5338a641de0 },
};
