//! Project templates embedded into the binary. `zigame new <template>` copies one
//! into a fresh folder (`Project.create`). The files live under
//! `src/templates/<name>/` (inside the module root, which `@embedFile`
//! requires); every scene must round-trip through the loader, which the tests
//! enforce.
//!
//! Files are listed **one by one**, not by walking a folder: `@embedFile` needs
//! a comptime-known path, and an explicit list is also the review gate on what
//! ships inside the binary. Contents are bytes, so an asset (the sandbox's
//! `assets/coin.wav`) is embedded exactly like a scene.
//!
//! **Behaviours are packages.** A template's scripts are not among its files:
//! they are the packages this engine carries (`packages/builtin.zig`), named in
//! `packages` and laid down by `Project.create` exactly as `zigame add
//! zigame:<name>` would, so the templates share one copy of each behaviour and
//! a project tunes them through their Script fields.
//!
//! Adding one: a folder under `src/templates/`, its files listed here with a
//! `description` and a `controls` line for the welcome sheet's card, and the
//! scene in canonical saved form (`docs/TEMPLATES.md` has the recipe; the
//! round-trip test in `project_tests.zig` is the gate).
//!
//! **Examples** (`examples`) are the same thing with more in them: small,
//! finished games grown from a template, which the welcome sheet opens as a
//! COPY in a folder the person picks (and `zigame new --example`). They live in
//! the binary for the same reason templates do, which is also what makes "never
//! edit the original" true by construction (docs/TEMPLATES.md → "Examples").
const std = @import("std");
/// A browser game writes no project files, so none of these are in its download.
const web = @import("builtin").cpu.arch.isWasm();
const prompts = @import("prompts.zig");

/// One file of a template, path relative to the project root (forward slashes).
pub const File = struct {
    path: []const u8,
    contents: []const u8,
};

pub const Template = struct {
    name: []const u8,
    /// One sentence: what you get. The welcome sheet's card shows it.
    description: []const u8,
    /// The keys the template's scripts read, without a trailing stop — the
    /// card renders it as "Controls: <this>". Empty when nothing is bound.
    controls: []const u8 = "",
    /// For an example: the template it was grown from (its card says so).
    /// Empty for a template.
    based_on: []const u8 = "",
    files: []const File,
    /// **The packages this engine carries that the template's scenes use**
    /// (`packages/builtin.zig`): laid down as `packages/<name>/` and pinned
    /// in `project.json` by `Project.create`, so a new project works offline
    /// and its behaviours are tuned through their Script fields, never edited.
    packages: []const []const u8 = &.{},
};

/// Every template, in the order a picker lists them.
pub const all = if (web) [_]Template{} else [_]Template{
    .{
        .name = "empty",
        .description = "A camera and a sun, nothing else.",
        .files = &.{
            .{ .path = "project.json", .contents = @embedFile("../templates/empty/project.json") },
            .{ .path = "scenes/main.json", .contents = @embedFile("../templates/empty/scenes/main.json") },
            // Every template ships a play test, so `zigame test .` says
            // something true from the first minute (docs/TESTING.md).
            .{ .path = "ui/title.json", .contents = @embedFile("../templates/empty/ui/title.json") },
            .{ .path = "ui/hud.json", .contents = @embedFile("../templates/empty/ui/hud.json") },
            .{ .path = "ui/pause.json", .contents = @embedFile("../templates/empty/ui/pause.json") },
            .{ .path = "ui/game_over.json", .contents = @embedFile("../templates/empty/ui/game_over.json") },
            .{ .path = "tests/play.lua", .contents = @embedFile("../templates/empty/tests/play.lua") },
            // Three things to try, offered as chips by the empty chat
            // (`project/prompts.zig`, docs/TEMPLATES.md -> "Example prompts").
            .{ .path = "prompts.json", .contents = @embedFile("../templates/empty/prompts.json") },
        },
    },
    .{
        .name = "sandbox3d",
        .description = "Camera, sun, ground plane, a spinning cube, a sphere that bounces on Play and carries a coin sound, and a HUD label.",
        .controls = "nothing bound yet — press Play and watch",
        .files = &.{
            .{ .path = "project.json", .contents = @embedFile("../templates/sandbox3d/project.json") },
            .{ .path = "scenes/main.json", .contents = @embedFile("../templates/sandbox3d/scenes/main.json") },
            // A sound to play: the Sphere carries it (`play_on_start` off, so it
            // is the script's or the agent's to trigger) and any script can fire
            // it with `zigame.audio.play("assets/coin.wav")`. 0.2 s, 48 kHz mono,
            // written by `audio/wav.zig`'s own blip generator.
            .{ .path = "assets/coin.wav", .contents = @embedFile("../templates/sandbox3d/assets/coin.wav") },
            // The starter material palette (docs/ASSETS.md -> "Materials as
            // files"): five surfaces an entity wears by naming the file in
            // `MeshRenderer.material`, and the set the editor's palette shows.
            .{ .path = "assets/materials/metal.json", .contents = @embedFile("../templates/sandbox3d/assets/materials/metal.json") },
            .{ .path = "assets/materials/plastic.json", .contents = @embedFile("../templates/sandbox3d/assets/materials/plastic.json") },
            .{ .path = "assets/materials/wood.json", .contents = @embedFile("../templates/sandbox3d/assets/materials/wood.json") },
            .{ .path = "assets/materials/glass.json", .contents = @embedFile("../templates/sandbox3d/assets/materials/glass.json") },
            .{ .path = "assets/materials/emissive.json", .contents = @embedFile("../templates/sandbox3d/assets/materials/emissive.json") },
            .{ .path = "ui/title.json", .contents = @embedFile("../templates/sandbox3d/ui/title.json") },
            .{ .path = "ui/hud.json", .contents = @embedFile("../templates/sandbox3d/ui/hud.json") },
            .{ .path = "ui/pause.json", .contents = @embedFile("../templates/sandbox3d/ui/pause.json") },
            .{ .path = "ui/game_over.json", .contents = @embedFile("../templates/sandbox3d/ui/game_over.json") },
            .{ .path = "tests/play.lua", .contents = @embedFile("../templates/sandbox3d/tests/play.lua") },
            .{ .path = "prompts.json", .contents = @embedFile("../templates/sandbox3d/prompts.json") },
        },
    },
    .{
        .name = "platformer",
        .description = "A side-view platformer: a PlayerController with coyote time and a variable jump (keyboard or gamepad), ten coins, a score label and a follow camera — every number is a slider in the drawer",
        .controls = "WASD, the arrow keys or a gamepad stick to move; Space or A to jump",
        .files = &.{
            .{ .path = "project.json", .contents = @embedFile("../templates/platformer/project.json") },
            .{ .path = "scenes/main.json", .contents = @embedFile("../templates/platformer/scenes/main.json") },
            // The coins and the score are `coins`', the camera `camera`'s
            // behaviours (below); this is the pickup sound the scene's coins
            // name in their `sound` field — the same blip the sandbox ships,
            // copied so the template folder is whole on disk.
            .{ .path = "assets/coin.wav", .contents = @embedFile("../templates/platformer/assets/coin.wav") },
            .{ .path = "ui/title.json", .contents = @embedFile("../templates/platformer/ui/title.json") },
            .{ .path = "ui/hud.json", .contents = @embedFile("../templates/platformer/ui/hud.json") },
            .{ .path = "ui/pause.json", .contents = @embedFile("../templates/platformer/ui/pause.json") },
            .{ .path = "ui/game_over.json", .contents = @embedFile("../templates/platformer/ui/game_over.json") },
            .{ .path = "tests/play.lua", .contents = @embedFile("../templates/platformer/tests/play.lua") },
            .{ .path = "prompts.json", .contents = @embedFile("../templates/platformer/prompts.json") },
        },
        .packages = &.{ "coins", "camera" },
    },
    .{
        .name = "top_down_2d",
        .description = "A top-down starter: an orthographic camera, a PlayerController on the plane (keyboard or gamepad), pickups, patrolling enemies and a counter",
        .controls = "WASD, the arrow keys or a gamepad stick to move over the plane",
        .files = &.{
            .{ .path = "project.json", .contents = @embedFile("../templates/top_down_2d/project.json") },
            .{ .path = "scenes/main.json", .contents = @embedFile("../templates/top_down_2d/scenes/main.json") },
            .{ .path = "scenes/win.json", .contents = @embedFile("../templates/top_down_2d/scenes/win.json") },
            .{ .path = "ui/title.json", .contents = @embedFile("../templates/top_down_2d/ui/title.json") },
            .{ .path = "ui/hud.json", .contents = @embedFile("../templates/top_down_2d/ui/hud.json") },
            .{ .path = "ui/pause.json", .contents = @embedFile("../templates/top_down_2d/ui/pause.json") },
            .{ .path = "ui/game_over.json", .contents = @embedFile("../templates/top_down_2d/ui/game_over.json") },
            .{ .path = "tests/play.lua", .contents = @embedFile("../templates/top_down_2d/tests/play.lua") },
            .{ .path = "prompts.json", .contents = @embedFile("../templates/top_down_2d/prompts.json") },
        },
        // The pickups and the counter.
        .packages = &.{"pickups"},
    },
    .{
        // A finished game's skeleton, not a room (after run 4,
        // 2026-10-14; docs/TEMPLATES.md -> "platformer_game"): three short
        // levels under a start scene with a `Levels` list, the progress kept
        // beside the saves, and every menu a finished game has. Components
        // only -- no script, so no package.
        .name = "platformer_game",
        .description = "A finished small game to grow: a title, three short levels in an order with progress kept, a level select, options, credits, pause, game over and Quit - every button one reaction row",
        .controls = "WASD, the arrow keys or a gamepad stick to move; Space or A to jump; Esc or Start to pause",
        .files = &.{
            .{ .path = "project.json", .contents = @embedFile("../templates/platformer_game/project.json") },
            .{ .path = "scenes/main.json", .contents = @embedFile("../templates/platformer_game/scenes/main.json") },
            .{ .path = "scenes/level1.json", .contents = @embedFile("../templates/platformer_game/scenes/level1.json") },
            .{ .path = "scenes/level2.json", .contents = @embedFile("../templates/platformer_game/scenes/level2.json") },
            .{ .path = "scenes/level3.json", .contents = @embedFile("../templates/platformer_game/scenes/level3.json") },
            .{ .path = "assets/coin.wav", .contents = @embedFile("../templates/platformer_game/assets/coin.wav") },
            .{ .path = "credits.json", .contents = @embedFile("../templates/platformer_game/credits.json") },
            .{ .path = "ui/title.json", .contents = @embedFile("../templates/platformer_game/ui/title.json") },
            .{ .path = "ui/hud.json", .contents = @embedFile("../templates/platformer_game/ui/hud.json") },
            .{ .path = "ui/pause.json", .contents = @embedFile("../templates/platformer_game/ui/pause.json") },
            .{ .path = "ui/game_over.json", .contents = @embedFile("../templates/platformer_game/ui/game_over.json") },
            .{ .path = "ui/level_complete.json", .contents = @embedFile("../templates/platformer_game/ui/level_complete.json") },
            .{ .path = "ui/the_end.json", .contents = @embedFile("../templates/platformer_game/ui/the_end.json") },
            .{ .path = "ui/levels.json", .contents = @embedFile("../templates/platformer_game/ui/levels.json") },
            .{ .path = "ui/options.json", .contents = @embedFile("../templates/platformer_game/ui/options.json") },
            .{ .path = "ui/credits.json", .contents = @embedFile("../templates/platformer_game/ui/credits.json") },
            .{ .path = "tests/play.lua", .contents = @embedFile("../templates/platformer_game/tests/play.lua") },
            .{ .path = "prompts.json", .contents = @embedFile("../templates/platformer_game/prompts.json") },
        },
    },
};

/// **The example projects**, in the order the welcome sheet's Examples card
/// lists them: finished small games, each grown from one of `all`.
pub const examples = if (web) [_]Template{} else [_]Template{
    .{
        .name = "mushroom_forest",
        .description = "You are the fox: pick the five mushrooms in a forest of solid trees, keep clear of three wolves that bite, then head home to the den",
        .controls = "WASD, the arrow keys or a gamepad stick to move",
        .based_on = "top_down_2d",
        .files = &.{
            .{ .path = "project.json", .contents = @embedFile("../templates/mushroom_forest/project.json") },
            .{ .path = "scenes/main.json", .contents = @embedFile("../templates/mushroom_forest/scenes/main.json") },
            .{ .path = "scenes/win.json", .contents = @embedFile("../templates/mushroom_forest/scenes/win.json") },
            .{ .path = "ui/title.json", .contents = @embedFile("../templates/mushroom_forest/ui/title.json") },
            .{ .path = "ui/hud.json", .contents = @embedFile("../templates/mushroom_forest/ui/hud.json") },
            .{ .path = "ui/pause.json", .contents = @embedFile("../templates/mushroom_forest/ui/pause.json") },
            .{ .path = "ui/game_over.json", .contents = @embedFile("../templates/mushroom_forest/ui/game_over.json") },
            .{ .path = "tests/play.lua", .contents = @embedFile("../templates/mushroom_forest/tests/play.lua") },
            .{ .path = "prompts.json", .contents = @embedFile("../templates/mushroom_forest/prompts.json") },
        },
        // The top-down template's package, unchanged: the example shows how far
        // data components go around its two behaviours.
        .packages = &.{"pickups"},
    },
    .{
        .name = "sky_climb",
        .description = "Climb to the flag on the summit: fifteen coins, spikes that send you back to the last flag you touched, and a camp flag halfway up",
        .controls = "WASD, the arrow keys or a gamepad stick to move; Space or A to jump",
        .based_on = "platformer",
        .files = &.{
            .{ .path = "project.json", .contents = @embedFile("../templates/sky_climb/project.json") },
            .{ .path = "scenes/main.json", .contents = @embedFile("../templates/sky_climb/scenes/main.json") },
            .{ .path = "scenes/win.json", .contents = @embedFile("../templates/sky_climb/scenes/win.json") },
            .{ .path = "assets/coin.wav", .contents = @embedFile("../templates/sky_climb/assets/coin.wav") },
            .{ .path = "ui/title.json", .contents = @embedFile("../templates/sky_climb/ui/title.json") },
            .{ .path = "ui/hud.json", .contents = @embedFile("../templates/sky_climb/ui/hud.json") },
            .{ .path = "ui/pause.json", .contents = @embedFile("../templates/sky_climb/ui/pause.json") },
            .{ .path = "ui/game_over.json", .contents = @embedFile("../templates/sky_climb/ui/game_over.json") },
            .{ .path = "tests/play.lua", .contents = @embedFile("../templates/sky_climb/tests/play.lua") },
            .{ .path = "prompts.json", .contents = @embedFile("../templates/sky_climb/prompts.json") },
        },
        .packages = &.{ "coins", "camera" },
    },
    .{
        .name = "afterimage",
        .description = "A two-player fighter: Rei and Kai, every move a line in a moves file, best-of-three rounds, a HUD and a camera that frames the fight",
        .controls = "Player one: WASD to move, J K L for light, medium, heavy, I for special; player two: the arrows and keypad 1 2 3 5; Esc or Start for the menu",
        .based_on = "empty",
        .files = &.{
            .{ .path = "project.json", .contents = @embedFile("../templates/afterimage/project.json") },
            .{ .path = "scenes/main.json", .contents = @embedFile("../templates/afterimage/scenes/main.json") },
            .{ .path = "assets/fighters/rei.moves.json", .contents = @embedFile("../templates/afterimage/assets/fighters/rei.moves.json") },
            .{ .path = "assets/fighters/kai.moves.json", .contents = @embedFile("../templates/afterimage/assets/fighters/kai.moves.json") },
            // The two fighters, made by the art pipeline from art/ (docs/FIGHTING.md -> "Animation").
            .{ .path = "assets/fighters/rei.glb", .contents = @embedFile("../templates/afterimage/assets/fighters/rei.glb") },
            .{ .path = "assets/fighters/kai.glb", .contents = @embedFile("../templates/afterimage/assets/fighters/kai.glb") },
            .{ .path = "art/fighter.py", .contents = @embedFile("../templates/afterimage/art/fighter.py") },
            .{ .path = "art/rei.json", .contents = @embedFile("../templates/afterimage/art/rei.json") },
            .{ .path = "art/kai.json", .contents = @embedFile("../templates/afterimage/art/kai.json") },
            .{ .path = "art/rei.blend.export.json", .contents = @embedFile("../templates/afterimage/art/rei.blend.export.json") },
            .{ .path = "art/kai.blend.export.json", .contents = @embedFile("../templates/afterimage/art/kai.blend.export.json") },
            .{ .path = "scripts/rounds.lua", .contents = @embedFile("../templates/afterimage/scripts/rounds.lua") },
            .{ .path = "ui/hud.json", .contents = @embedFile("../templates/afterimage/ui/hud.json") },
            .{ .path = "ui/pause.json", .contents = @embedFile("../templates/afterimage/ui/pause.json") },
            .{ .path = "tests/play.lua", .contents = @embedFile("../templates/afterimage/tests/play.lua") },
            // The evening before the fight: a film, a conversation and a quest
            // (docs/STORY.md -> "One to take apart").
            .{ .path = "scenes/gate.json", .contents = @embedFile("../templates/afterimage/scenes/gate.json") },
            .{ .path = "timelines/evening.timeline.json", .contents = @embedFile("../templates/afterimage/timelines/evening.timeline.json") },
            .{ .path = "talks/gate.talk.json", .contents = @embedFile("../templates/afterimage/talks/gate.talk.json") },
            .{ .path = "quests/evening.quest.json", .contents = @embedFile("../templates/afterimage/quests/evening.quest.json") },
            .{ .path = "scripts/walk.lua", .contents = @embedFile("../templates/afterimage/scripts/walk.lua") },
            .{ .path = "cues/bell.cue.json", .contents = @embedFile("../templates/afterimage/cues/bell.cue.json") },
            .{ .path = "assets/sounds/bell.wav", .contents = @embedFile("../templates/afterimage/assets/sounds/bell.wav") },
            .{ .path = "assets/sounds/bell.wav.recipe.json", .contents = @embedFile("../templates/afterimage/assets/sounds/bell.wav.recipe.json") },
            .{ .path = "assets/sounds/gate.wav", .contents = @embedFile("../templates/afterimage/assets/sounds/gate.wav") },
            .{ .path = "assets/sounds/gate.wav.recipe.json", .contents = @embedFile("../templates/afterimage/assets/sounds/gate.wav.recipe.json") },
            .{ .path = "assets/sounds/thud.wav", .contents = @embedFile("../templates/afterimage/assets/sounds/thud.wav") },
            .{ .path = "assets/sounds/thud.wav.recipe.json", .contents = @embedFile("../templates/afterimage/assets/sounds/thud.wav.recipe.json") },
            .{ .path = "credits.json", .contents = @embedFile("../templates/afterimage/credits.json") },
            .{ .path = "tests/gate.lua", .contents = @embedFile("../templates/afterimage/tests/gate.lua") },
            .{ .path = "prompts.json", .contents = @embedFile("../templates/afterimage/prompts.json") },
        },
    },
    .{
        .name = "seedworld",
        .description = "A planet from a seed: drop from orbit with no loading screen, walk the round world, dig anywhere, find the ruins the seed placed by rule",
        .controls = "W and S to walk, A and D to turn, E to dig; Esc or Start for the menu",
        .based_on = "empty",
        .files = &.{
            .{ .path = "project.json", .contents = @embedFile("../templates/seedworld/project.json") },
            .{ .path = "scenes/main.json", .contents = @embedFile("../templates/seedworld/scenes/main.json") },
            .{ .path = "assets/seedworld.gen.json", .contents = @embedFile("../templates/seedworld/assets/seedworld.gen.json") },
            .{ .path = "assets/ruins.wfc.json", .contents = @embedFile("../templates/seedworld/assets/ruins.wfc.json") },
            .{ .path = "scripts/explorer.lua", .contents = @embedFile("../templates/seedworld/scripts/explorer.lua") },
            .{ .path = "ui/hud.json", .contents = @embedFile("../templates/seedworld/ui/hud.json") },
            .{ .path = "ui/pause.json", .contents = @embedFile("../templates/seedworld/ui/pause.json") },
            .{ .path = "tests/play.lua", .contents = @embedFile("../templates/seedworld/tests/play.lua") },
            .{ .path = "prompts.json", .contents = @embedFile("../templates/seedworld/prompts.json") },
        },
    },
    .{
        .name = "swarmfall",
        .description = "Co-op horde defence: waves of thousands flood a valley, pour through the gap and climb the wall; fly builders, place turrets, hold the base — up to four players in lockstep",
        .controls = "WASD to fly, Space to build a turret, F to fire, Enter to start; player two the arrows, keypad 0 and keypad Enter; Esc or Back for the menu",
        .based_on = "empty",
        .files = &.{
            .{ .path = "project.json", .contents = @embedFile("../templates/swarmfall/project.json") },
            .{ .path = "scenes/main.json", .contents = @embedFile("../templates/swarmfall/scenes/main.json") },
            // The short one: one wave, no title (what most play tests play).
            .{ .path = "scenes/drill.json", .contents = @embedFile("../templates/swarmfall/scenes/drill.json") },
            // The swarm's creature, made by the art pipeline from art/ (docs/ASSETS.md).
            .{ .path = "assets/creatures/swarmling.glb", .contents = @embedFile("../templates/swarmfall/assets/creatures/swarmling.glb") },
            // Its mid-distance level, the same description's `lods.mid`
            // (docs/SCALE.md -> "A mid-distance mesh").
            .{ .path = "assets/creatures/swarmling_lod.glb", .contents = @embedFile("../templates/swarmfall/assets/creatures/swarmling_lod.glb") },
            .{ .path = "art/creature.py", .contents = @embedFile("../templates/swarmfall/art/creature.py") },
            .{ .path = "art/swarmling.json", .contents = @embedFile("../templates/swarmfall/art/swarmling.json") },
            .{ .path = "art/swarmling.blend.export.json", .contents = @embedFile("../templates/swarmfall/art/swarmling.blend.export.json") },
            .{ .path = "art/swarmling_lod.blend.export.json", .contents = @embedFile("../templates/swarmfall/art/swarmling_lod.blend.export.json") },
            .{ .path = "scripts/game.lua", .contents = @embedFile("../templates/swarmfall/scripts/game.lua") },
            .{ .path = "scripts/builder.lua", .contents = @embedFile("../templates/swarmfall/scripts/builder.lua") },
            .{ .path = "scripts/turret.lua", .contents = @embedFile("../templates/swarmfall/scripts/turret.lua") },
            .{ .path = "ui/title.json", .contents = @embedFile("../templates/swarmfall/ui/title.json") },
            .{ .path = "ui/hud.json", .contents = @embedFile("../templates/swarmfall/ui/hud.json") },
            .{ .path = "ui/game_over.json", .contents = @embedFile("../templates/swarmfall/ui/game_over.json") },
            .{ .path = "ui/pause.json", .contents = @embedFile("../templates/swarmfall/ui/pause.json") },
            .{ .path = "tests/play.lua", .contents = @embedFile("../templates/swarmfall/tests/play.lua") },
            .{ .path = "prompts.json", .contents = @embedFile("../templates/swarmfall/prompts.json") },
            .{ .path = "README.md", .contents = @embedFile("../templates/swarmfall/README.md") },
        },
    },
    .{
        .name = "knockabout",
        .description = "Wobbly workers load a truck on a construction site: seven crates, a wall to knock down, a crane, up to four players on one keyboard or online (state sync), bots for the rest",
        .controls = "WASD or a stick to walk, Space or A to grab; player two on the same keyboard: the arrows and Enter; Esc or Start for the menu",
        .based_on = "empty",
        .files = &.{
            .{ .path = "project.json", .contents = @embedFile("../templates/knockabout/project.json") },
            .{ .path = "scenes/main.json", .contents = @embedFile("../templates/knockabout/scenes/main.json") },
            .{ .path = "scripts/worker.lua", .contents = @embedFile("../templates/knockabout/scripts/worker.lua") },
            .{ .path = "scripts/site.lua", .contents = @embedFile("../templates/knockabout/scripts/site.lua") },
            .{ .path = "scripts/crane.lua", .contents = @embedFile("../templates/knockabout/scripts/crane.lua") },
            .{ .path = "ui/pause.json", .contents = @embedFile("../templates/knockabout/ui/pause.json") },
            .{ .path = "assets/wall.glb", .contents = @embedFile("../templates/knockabout/assets/wall.glb") },
            .{ .path = "assets/thud.wav", .contents = @embedFile("../templates/knockabout/assets/thud.wav") },
            .{ .path = "assets/thud.wav.recipe.json", .contents = @embedFile("../templates/knockabout/assets/thud.wav.recipe.json") },
            .{ .path = "credits.json", .contents = @embedFile("../templates/knockabout/credits.json") },
            .{ .path = "tests/play.lua", .contents = @embedFile("../templates/knockabout/tests/play.lua") },
            .{ .path = "prompts.json", .contents = @embedFile("../templates/knockabout/prompts.json") },
        },
    },
};

/// The template OR example called `name`, or null — what `Project.create`
/// makes a project from, so an example is created exactly like a template.
pub fn find(name: []const u8) ?*const Template {
    for (&all) |*template| {
        if (std.mem.eql(u8, template.name, name)) return template;
    }
    return findExample(name);
}

/// The example called `name`, or null.
pub fn findExample(name: []const u8) ?*const Template {
    for (&examples) |*example| {
        if (std.mem.eql(u8, example.name, name)) return example;
    }
    return null;
}

/// The template's `scenes/main.json`, the one file every template has besides
/// its manifest. Null would mean a template that `project_tests.zig` rejects.
pub fn sceneOf(template: *const Template) ?[]const u8 {
    for (template.files) |file| {
        if (std.mem.eql(u8, file.path, template_scene)) return file.contents;
    }
    return null;
}

/// The scene every template opens on (`sceneOf`; docs/TEMPLATES.md -> "Adding a template").
pub const template_scene = "scenes/main.json";

/// **A template's suggestions in a project that is no longer that template.**
/// `held` is the project's `prompts.json` as read, `default_scene` its
/// manifest's. Answers the template or example whose shipped three `held` is,
/// untouched, when the project no longer opens on that template's scene: the
/// game has become something else, and the three are about what it was (Runs
/// 8 and 9: a fighting game grown from `platformer_game`, opening on
/// `scenes/fight.json`, still offered "Add a fourth level … after The Guard").
/// Null for prompts the project wrote itself, and for a template's three in
/// a project that still opens where the template did. The empty chat shows
/// none of an outgrown set and `zigame check` asks for three about the game
/// (docs/TEMPLATES.md -> "Example prompts").
pub fn outgrownPrompts(allocator: std.mem.Allocator, held: *const prompts.Prompts, default_scene: []const u8) error{OutOfMemory}!?*const Template {
    if (held.count == 0 or std.mem.eql(u8, default_scene, template_scene)) return null;
    for (&all) |*template| {
        if (try shipsPrompts(allocator, template, held)) return template;
    }
    for (&examples) |*example| {
        if (try shipsPrompts(allocator, example, held)) return example;
    }
    return null;
}

fn shipsPrompts(allocator: std.mem.Allocator, template: *const Template, held: *const prompts.Prompts) error{OutOfMemory}!bool {
    for (template.files) |file| {
        if (!std.mem.eql(u8, file.path, prompts.file_name)) continue;
        const shipped = try prompts.parse(allocator, file.contents);
        return shipped.eql(held);
    }
    return false;
}
