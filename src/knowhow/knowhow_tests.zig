//! **`how_to` answers what agents ask.** The questions are the ones agents took
//! to the guides in the recorded runs — their searches and `get_schema` calls in
//! the Lamplighter, Afterimage and fox runs (2026-11 and 2026-12), each put in
//! words — with the thing that answers them, which must be among the first three
//! hits.
const std = @import("std");
const knowhow = @import("knowhow.zig");
const search = @import("search.zig");
const answer = @import("answer.zig");
const answer_budget = @import("../mcp/answer_budget.zig");

const testing = std.testing;

/// A question and the name, or the heading, that answers it. Several: any.
const Mined = struct { ask: []const u8, hits: []const []const u8 };

pub const mined = [_]Mined{
    .{ .ask = "cut hair on an animal", .hits = &.{ "Fur on an animal", "zigame.fur.dye", "Fur" } },
    .{ .ask = "zigame.fur.cut", .hits = &.{"zigame.fur.cut"} },
    .{ .ask = "make a door open when the player is near", .hits = &.{"Door"} },
    .{ .ask = "play a sound from a script", .hits = &.{"zigame.audio.play"} },
    .{ .ask = "show a screen from a script", .hits = &.{"zigame.ui.show"} },
    .{ .ask = "hide a screen", .hits = &.{ "zigame.ui.hide", "zigame.ui.show" } },
    .{ .ask = "keep a script running while the game is paused", .hits = &.{ "Script", "While the world is paused", "zigame.ui.pause" } },
    .{ .ask = "spawn a prefab from lua", .hits = &.{"zigame.world.spawn_prefab"} },
    .{ .ask = "burst of particles at a position", .hits = &.{ "zigame.particles.burst", "zigame.particles.burst_at" } },
    .{ .ask = "custom material shader", .hits = &.{ "Custom materials", "Material", "CustomMaterial" } },
    .{ .ask = "move many entities at once fast", .hits = &.{"zigame.world.set_many"} },
    // An agent that looped over set_component and get_entity, one call an entity.
    .{ .ask = "set a component on many entities in one call", .hits = &.{"edit_entities"} },
    .{ .ask = "read the fields of many entities at once", .hits = &.{"get_entities"} },
    .{ .ask = "world position to screen position", .hits = &.{"zigame.camera.world_to_screen"} },
    .{ .ask = "change the volume of the music bus from a script", .hits = &.{"zigame.audio.set_bus_volume"} },
    .{ .ask = "make a sound effect file", .hits = &.{"make_sound"} },
    .{ .ask = "read a game variable in a script", .hits = &.{"zigame.vars.get"} },
    .{ .ask = "play an animation clip on a model", .hits = &.{ "Animator", "zigame.animation.play" } },
    .{ .ask = "play two animations at once on one character", .hits = &.{ "AnimationLayers", "zigame.animation.set_layer" } },
    .{ .ask = "swing a sword while walking", .hits = &.{ "AnimationLayers", "zigame.animation.set_layer" } },
    .{ .ask = "animate only the upper body", .hits = &.{ "AnimationLayers", "zigame.animation.set_layer" } },
    .{ .ask = "additive animation for a recoil", .hits = &.{"AnimationLayers"} },
    .{ .ask = "list the bones of a model", .hits = &.{"zigame.animation.bones"} },
    .{ .ask = "attach a sword to a hand bone", .hits = &.{"BoneAttachment"} },
    .{ .ask = "take a screenshot in a play test", .hits = &.{"t.screenshot"} },
    .{ .ask = "press a button in a play test", .hits = &.{"t.press"} },
    .{ .ask = "move the menu focus to a button", .hits = &.{ "zigame.ui.set_focus", "zigame.ui.focus" } },
    .{ .ask = "save the best score", .hits = &.{ "Levels", "zigame.save.write" } },
    .{ .ask = "players join with controllers on a join screen", .hits = &.{ "zigame.input.join", "zigame.input.joining", "zigame.input.local_players", "t.join_screen", "PlayerSlot" } },
    .{ .ask = "slow motion", .hits = &.{"zigame.time.set_scale"} },
    .{ .ask = "impact frames on a heavy hit", .hits = &.{ "PostProcess", "FightCamera", "zigame.fight.impact" } },
    .{ .ask = "state of a fighter", .hits = &.{ "zigame.fight.state", "Fighter" } },
    .{ .ask = "start a rematch", .hits = &.{"zigame.fight.rematch"} },
    .{ .ask = "pushback in moves.json", .hits = &.{ "The moves file", "moves.json", "`hit`" } },
    .{ .ask = "compare a frame with a golden image in a test", .hits = &.{"t.expect_golden"} },
    .{ .ask = "event when a screen is shown", .hits = &.{"screen_shown"} },
    .{ .ask = "raycast from the camera", .hits = &.{ "zigame.physics.raycast", "zigame.camera.ray" } },
    .{ .ask = "is the player on the ground", .hits = &.{"zigame.physics.is_grounded"} },
    .{ .ask = "vibrate the controller", .hits = &.{"zigame.input.rumble"} },
    .{ .ask = "children of an entity", .hits = &.{"self:children"} },
    .{ .ask = "tilemap from a file", .hits = &.{"Tilemap"} },
    .{ .ask = "tunable values of a script in the inspector", .hits = &.{"zigame.fields"} },
    .{ .ask = "event when a level is completed", .hits = &.{"level_completed"} },
    .{ .ask = "run something after two seconds", .hits = &.{ "zigame.after", "zigame.wait" } },
    .{ .ask = "elapsed time", .hits = &.{ "zigame.time.elapsed", "zigame.time.now" } },
    .{ .ask = "flash an enemy white when hit", .hits = &.{"HitFlash"} },
    .{ .ask = "shake the camera", .hits = &.{ "zigame.camera.shake", "FightCamera" } },
    .{ .ask = "bullet hole on a wall", .hits = &.{"Decal"} },
    .{ .ask = "scale of an imported model", .hits = &.{ "import_asset", "Import settings", "set_import_settings" } },
    .{ .ask = "count picked up coins", .hits = &.{"Collectible"} },
    .{ .ask = "top down camera that follows the player", .hits = &.{"FollowCamera"} },
    .{ .ask = "moving platform", .hits = &.{"Mover"} },
    .{ .ask = "fog and a night sky", .hits = &.{"Environment"} },
    .{ .ask = "bloom so bright lamps glow", .hits = &.{"PostProcess"} },
    .{ .ask = "a flag waving in the wind", .hits = &.{"Cloth"} },
    .{ .ask = "rope bridge", .hits = &.{"Rope"} },
    .{ .ask = "limp body when a character dies", .hits = &.{ "ActiveRagdoll", "Ragdoll", "zigame.ragdoll.limp" } },
    .{ .ask = "cartoon outline", .hits = &.{ "Outline", "FaceShading" } },
    .{ .ask = "find an entity by name", .hits = &.{"zigame.world.find"} },
    .{ .ask = "rain and dust particles", .hits = &.{"ParticleEmitter"} },
    .{ .ask = "health bar over an enemy", .hits = &.{ "Bar", "Health" } },
    .{ .ask = "enemies that chase the player around walls", .hits = &.{ "NavAgent", "zigame.nav.go_to" } },
    .{ .ask = "load another scene", .hits = &.{"zigame.scene.load"} },
    .{ .ask = "random number in a script", .hits = &.{"math.random"} },
    .{ .ask = "damage everything in a radius", .hits = &.{ "zigame.physics.overlap_sphere", "Damage" } },
    .{ .ask = "jump pad", .hits = &.{ "Launcher", "zigame.physics.jump", "Bouncer", "Trigger" } },
    .{ .ask = "respawn the player at a checkpoint", .hits = &.{ "Respawn", "Checkpoint", "SaveTrigger" } },
};

/// Where every effect starts: the component, the call, the two tools and the list of the ready ones.
const effect_answers = [_][]const u8{ "Effect", "zigame.effects.play", "make_effect", "effects", "The ready set" };

/// What an effect is for, in the words of somebody who does not know that
/// there are any.
const of_effects = [_]Mined{
    .{ .ask = "a campfire with smoke", .hits = &effect_answers },
    .{ .ask = "set the house on fire", .hits = &effect_answers },
    // (What falls from the sky over all of a scene is the weather's.)
    .{ .ask = "a cloud that rains", .hits = &(effect_answers ++ .{"Weather"}) },
    .{ .ask = "a snow globe", .hits = &(effect_answers ++ .{"Weather"}) },
    .{ .ask = "a big explosion", .hits = &effect_answers },
    .{ .ask = "sparks when a sword hits metal", .hits = &effect_answers },
    .{ .ask = "dust when the player lands", .hits = &effect_answers },
    .{ .ask = "a glowing magic portal", .hits = &effect_answers },
    .{ .ask = "a spell that heals", .hits = &effect_answers },
    .{ .ask = "lightning strikes a tree", .hits = &effect_answers },
    .{ .ask = "a torch on a wall", .hits = &effect_answers },
    .{ .ask = "a trail behind a sword", .hits = &effect_answers },
    .{ .ask = "blood when an enemy is hit", .hits = &effect_answers },
    .{ .ask = "play an effect from a script", .hits = &.{"zigame.effects.play"} },
    .{ .ask = "a visual effect from a description", .hits = &.{"make_effect"} },
};

/// Not from a recorded run: what a person asks of a first game, in words the
/// engine does not use.
pub const plain = [_]Mined{
    .{ .ask = "wall jump", .hits = &.{"zigame.physics.wall"} },
    .{ .ask = "enemy patrols between two points", .hits = &.{ "Mover", "NavAgent" } },
    .{ .ask = "check if two things touch", .hits = &.{"zigame.physics.overlaps"} },
    .{ .ask = "save game to a slot", .hits = &.{"zigame.save.write"} },
    .{ .ask = "water the player can swim in", .hits = &.{"Buoyancy"} },
    .{ .ask = "how high is the water here", .hits = &.{"zigame.water.height"} },
    .{ .ask = "publish to itch", .hits = &.{"plan_publish"} },
    .{ .ask = "import a glb model", .hits = &.{ "import_asset", "import_assets" } },
    .{ .ask = "an npc that follows the player", .hits = &.{ "NavAgent", "zigame.nav.go_to" } },
    .{ .ask = "send a character to a place from a script", .hits = &.{"zigame.nav.go_to"} },
    .{ .ask = "an npc that opens doors", .hits = &.{ "NavAgent", "NavLink" } },
    .{ .ask = "npcs jump over gaps", .hits = &.{ "NavAgent", "NavLink" } },
    .{ .ask = "npcs walk round the mud", .hits = &.{ "NavArea", "NavAgent" } },
    .{ .ask = "an enemy that hides from the player", .hits = &.{"zigame.nav.best_spot"} },
    .{ .ask = "how far is it on foot", .hits = &.{"zigame.nav.distance"} },
    .{ .ask = "a random place an npc can walk to", .hits = &.{"zigame.nav.random"} },
    .{ .ask = "why does my npc not move", .hits = &.{ "nav_report", "zigame.nav.state" } },
    .{ .ask = "bake a navmesh for the level", .hits = &.{"NavMesh"} },
    .{ .ask = "camera zoom", .hits = &.{"Camera"} },
    .{ .ask = "spawn enemies every few seconds", .hits = &.{"Spawner"} },
    .{ .ask = "500 bouncing balls in different colors", .hits = &.{"Spawner"} },
    .{ .ask = "many copies of the same thing", .hits = &.{"Spawner"} },
    .{ .ask = "make the player lose a life when falling off", .hits = &.{ "Damage", "Health", "Respawn", "PlayerController" } },
    .{ .ask = "fade to black between scenes", .hits = &.{ "SceneLoader", "zigame.ui.fade" } },
    .{ .ask = "change the game's title and icon", .hits = &.{ "set_window_settings", "set_metadata_settings" } },
    .{ .ask = "how fast does my game run", .hits = &.{ "bench", "perf", "get_perf_settings", "frame_stats" } },
    .{ .ask = "why is my game slow", .hits = &.{ "get_perf", "zigame perf", "Why is it slow?" } },
    .{ .ask = "my game stutters", .hits = &.{ "get_perf", "zigame perf", "The last ten minutes" } },
    .{ .ask = "what takes up so much memory", .hits = &.{ "get_perf", "zigame perf", "What holds the memory?" } },
    .{ .ask = "is there a memory leak in my scripts", .hits = &.{ "get_perf", "zigame perf", "What holds the memory?" } },
    // The row says it in a few sentences and names that section.
    .{ .ask = "how big is my download", .hits = &.{ "How big the download is", "How big a game is to download" } },
    .{ .ask = "show me where the overdraw is", .hits = &.{ "screenshot", "set_debug_draw", "Views of what a picture costs" } },
    .{ .ask = "how many lights reach each part of the picture", .hits = &.{ "screenshot", "set_debug_draw", "Views of what a picture costs" } },
    .{ .ask = "which models have no detail levels", .hits = &.{ "screenshot", "set_debug_draw", "Views of what a picture costs" } },
    .{ .ask = "change the player's color", .hits = &.{"Material"} },
    .{ .ask = "change the color of an object", .hits = &.{"Material"} },
    .{ .ask = "make an object glow", .hits = &.{ "Material", "PostProcess" } },
    .{ .ask = "turret that shoots the player", .hits = &.{"Shooter"} },
    .{ .ask = "day night cycle", .hits = &.{"Environment"} },
    .{ .ask = "mouse look first person", .hits = &.{"PlayerController"} },
    .{ .ask = "destroy an object after a while", .hits = &.{"Lifetime"} },
    .{ .ask = "background music that loops", .hits = &.{"Music"} },
    .{ .ask = "lock a door until the player has a key", .hits = &.{"Door"} },
    .{ .ask = "quit button", .hits = &.{"zigame.app.quit"} },
    .{ .ask = "translate the game into german", .hits = &.{ "set_strings", "get_strings" } },
    .{ .ask = "climb a wall with hands and feet", .hits = &.{ "LimbIk", "zigame.animation.find", "zigame.animation.reach" } },
    .{ .ask = "make the head look at the player", .hits = &.{ "zigame.animation.look_at", "LimbIk" } },
    .{ .ask = "put a hand on a ledge", .hits = &.{ "LimbIk", "zigame.animation.find", "zigame.animation.reach" } },
    .{ .ask = "knock a character over and have it get up again", .hits = &.{ "Ragdoll", "zigame.ragdoll.fall", "zigame.ragdoll.push", "zigame.ragdoll.get_up" } },
    .{ .ask = "which body part did the bullet hit", .hits = &.{ "zigame.physics.raycast", "zigame.ragdoll.push", "Ragdoll" } },
    .{ .ask = "turn a bone by hand over the animation", .hits = &.{ "PosedBones", "zigame.animation.turn_bone", "pose_bones" } },
    .{ .ask = "save the pose a character stands in", .hits = &.{"pose_bones"} },
    .{ .ask = "set the blend shapes of a face from a script", .hits = &.{ "BlendShapes", "zigame.animation.set_shapes", "zigame.animation.set_shape" } },
    .{ .ask = "list the morph targets a model has", .hits = &.{ "blend_shapes", "BlendShapes", "zigame.animation.shapes" } },
    .{ .ask = "point the tail at something", .hits = &.{ "LimbIk", "zigame.animation.reach" } },
    .{ .ask = "use the walk of another model on my character", .hits = &.{"borrow_clips"} },
    .{ .ask = "retarget an animation to a character with other proportions", .hits = &.{"borrow_clips"} },
    // What the people who play it need.
    .{ .ask = "let the player change the keys", .hits = &.{ "The controls page", "SettingsPage", "zigame.player.controls", "player_settings" } },
    .{ .ask = "show which button to press", .hits = &.{ "Button prompts", "zigame.input.device" } },
    .{ .ask = "subtitles for what a voice says", .hits = &.{ "Subtitles", "subtitles", "zigame.subtitles.say" } },
    .{ .ask = "colors for color blind players", .hits = &.{ "Colours", "check_colorblind" } },
    .{ .ask = "can a colour blind person play it", .hits = &.{ "Colours", "check_colorblind" } },
    .{ .ask = "play the game with one hand", .hits = &.{"One hand"} },
    .{ .ask = "read the menu aloud to a blind player", .hits = &.{ "Read aloud", "zigame.player.read_aloud" } },
    .{ .ask = "double tap to dodge", .hits = &.{ "Input map", "set_input_map" } },
    .{ .ask = "different buttons while driving a car", .hits = &.{ "Input map", "zigame.input.enter_context" } },
    .{ .ask = "pause when the controller loses its battery", .hits = &.{ "Input map", "The screen of a lost controller" } },
    .{ .ask = "aim by tilting the controller", .hits = &.{"Input map"} },
    .{ .ask = "make a cutscene", .hits = &.{ "Timeline", "set_timeline", story_recipe } },
    .{ .ask = "skip the cutscene", .hits = &.{ "Timeline", "Skipping", "zigame.timeline.skip", "play_timeline" } },
    .{ .ask = "dialogue tree with choices", .hits = &.{ "Talk", story_recipe } },
    .{ .ask = "talk to a character", .hits = &.{ "Talk", "zigame.talk.start", story_recipe } },
    .{ .ask = "a quest with steps", .hits = &.{ "Quests", story_recipe } },
    .{ .ask = "give the player a mission", .hits = &.{ "Quests", "zigame.quest.start", story_recipe } },
    .{ .ask = "subtitles under the picture", .hits = &.{ "subtitles", "Subtitles", "The picture" } },
} ++ around_corners;
const story_recipe = "A story: a conversation, a quest and a film";

/// What a game with more than a menu asks of its screens (docs/UI.md), in the words of
/// somebody who does not know what the parts are called.
const on_screens = [_]Mined{
    .{ .ask = "show the character on the inventory screen", .hits = &.{"ModelView"} },
    .{ .ask = "3d model in the ui", .hits = &.{"ModelView"} },
    .{ .ask = "a turning preview of the item in a shop", .hits = &.{"ModelView"} },
    .{ .ask = "a list with thousands of rows", .hits = &.{ "List", "zigame.ui.set_items", "Lists" } },
    .{ .ask = "show the buffs under each party member", .hits = &.{"A list in a row"} },
    .{ .ask = "a quest with its goals under it", .hits = &.{"Quests"} },
    .{ .ask = "a list of quests with the goals of each in its row", .hits = &.{ "Quests", "zigame.quest.list" } },
    .{ .ask = "a list inside a list", .hits = &.{ "A list in a row", "List" } },
    .{ .ask = "scroll a panel that is too long", .hits = &.{ "Panel", "Scrolling", "zigame.ui.scroll_to" } },
    .{ .ask = "let the player type a name", .hits = &.{ "TextField", "Typing" } },
    .{ .ask = "a slider on a settings screen", .hits = &.{ "Slider", "Setting" } },
    .{ .ask = "a tooltip over an item", .hits = &.{"Tooltip"} },
    .{ .ask = "right click menu", .hits = &.{"ContextMenu"} },
    .{ .ask = "a confirmation dialog", .hits = &.{"zigame.ui.ask"} },
    .{ .ask = "ask are you sure before deleting", .hits = &.{"zigame.ui.ask"} },
    .{ .ask = "a yes or no question", .hits = &.{"zigame.ui.ask"} },
    .{ .ask = "drag an item to a slot", .hits = &.{ "Draggable", "DropSlot" } },
    .{ .ask = "a window the player can move", .hits = &.{"Window"} },
    .{ .ask = "let the player choose the language", .hits = &.{ "zigame.ui.set_language", "In more than one language" } },
    .{ .ask = "slide a panel in when the screen opens", .hits = &.{ "Motion", "zigame.ui.play" } },
    .{ .ask = "cooldown on an action button", .hits = &.{ "Bar", "Bars and cooldowns" } },
    .{ .ask = "do my screens fit every window size", .hits = &.{ "screen_check", "Checking every screen" } },
    .{ .ask = "click a button by its name in a play test", .hits = &.{"t.click"} },
};

/// `Environment.bounced_light`, in the words of other engines and of nobody's.
const around_corners = [_]Mined{
    .{ .ask = "global illumination", .hits = &.{"Environment"} },
    .{ .ask = "realistic lighting", .hits = &.{"Environment"} },
    .{ .ask = "indirect lighting", .hits = &.{"Environment"} },
    .{ .ask = "lightmaps", .hits = &.{"Environment"} },
    .{ .ask = "ray tracing", .hits = &.{"Environment"} },
    .{ .ask = "ray traced global illumination", .hits = &.{"Environment"} },
    .{ .ask = "make light bounce", .hits = &.{"Environment"} },
    .{ .ask = "my room is too bright", .hits = &.{"Environment"} },
};

/// The index of this test binary, once it has one.
var kept: ?*knowhow.Engine = null;

/// **The engine's index, built once for every test of a run**: reading 2 MB of
/// docs takes a Debug build seconds, and nothing writes to it afterwards.
pub fn sharedEngine() !*const knowhow.Engine {
    if (kept == null) kept = try knowhow.Engine.create(std.heap.page_allocator);
    return kept.?;
}

const Found = struct {
    arena: std.heap.ArenaAllocator,
    engine: *const knowhow.Engine,

    fn init() !Found {
        return .{ .arena = .init(testing.allocator), .engine = try sharedEngine() };
    }

    fn deinit(self: *Found) void {
        self.arena.deinit();
    }

    fn top(self: *Found, ask: []const u8) ![]const search.Hit {
        const arena = self.arena.allocator();
        const indexes = [_]*const search.Index{&self.engine.index};
        const question = try search.ask(arena, &indexes, ask);
        return answer.pick(arena, try search.rank(arena, &indexes, &question), 3);
    }
};

pub fn isHit(entry: *const knowhow.Entry, wanted: []const []const u8) bool {
    for (wanted) |name| {
        for (entry.names) |own| if (std.mem.eql(u8, own, name)) return true;
        if (entry.kind == .doc and std.mem.indexOf(u8, entry.section, name) != null) return true;
    }
    return false;
}

test "how_to: the index is built and let go with nothing left behind" {
    const engine = try knowhow.Engine.create(testing.allocator);
    engine.destroy();
}

test "how_to: a question agents took to the guides has its answer in the first three hits" {
    var found = try Found.init();
    defer found.deinit();
    var missed: usize = 0;
    for (mined ++ plain ++ of_effects ++ on_screens) |question| {
        const hits = try found.top(question.ask);
        const hit = for (hits) |candidate| {
            if (isHit(candidate.entry, question.hits)) break true;
        } else false;
        if (hit) continue;
        missed += 1;
        std.debug.print("\"{s}\" wants {s}; got", .{ question.ask, question.hits[0] });
        for (hits) |got| std.debug.print(" [{s} {s} {d:.1}]", .{ got.entry.kind.label(), got.entry.name(), got.score });
        std.debug.print("\n", .{});
    }
    try testing.expectEqual(@as(usize, 0), missed);
}

test "how_to: who asks for a colour finds Material first" {
    var found = try Found.init();
    defer found.deinit();
    for ([_][]const u8{ "change the player's color", "change the colour of a wall", "tint a mesh" }) |ask| {
        errdefer std.debug.print("asked \"{s}\"\n", .{ask});
        try testing.expectEqualStrings("Material", (try found.top(ask))[0].entry.name());
    }
    try testing.expectEqualStrings("Fur", (try found.top("tint the tips of the fur"))[0].entry.name());
}

test "how_to: a sunset, light shafts and fog in a valley name the air and the full sky" {
    var found = try Found.init();
    defer found.deinit();
    var missed: usize = 0;
    for ([_][]const u8{ "sunset", "sky at dusk", "god rays", "light shafts", "fog in a valley" }) |ask| {
        const text = try answer.write(found.arena.allocator(), found.engine, &.{}, .{ .about = ask });
        for ([_][]const u8{ "air that light shines through", "atmosphere_model full" }) |field| {
            if (std.mem.indexOf(u8, text, field) != null) continue;
            missed += 1;
            std.debug.print("\"{s}\" does not name {s}:\n{s}\n", .{ ask, field, text });
        }
    }
    try testing.expectEqual(@as(usize, 0), missed);
}

test "how_to: rain, a storm, snow, clouds, a wet road and wind in the trees name the Weather, lamps at night the NightLight" {
    var found = try Found.init();
    defer found.deinit();
    var missed: usize = 0;
    for ([_][2][]const u8{
        .{ "rain", "Weather" },              .{ "storm", "Weather" },                   .{ "snow", "Weather" },
        .{ "clouds", "Weather" },            .{ "wet road", "Weather" },                .{ "wind in the trees", "Weather" },
        .{ "grass in the wind", "Weather" }, .{ "thunder and lightning", "Weather" },   .{ "a sandstorm", "Weather" },
        .{ "a windy day", "Weather" },       .{ "a blizzard", "Weather" },              .{ "an overcast sky", "Weather" },
        .{ "lamps at night", "NightLight" }, .{ "street lamps at dusk", "NightLight" },
    }) |question| {
        const text = try answer.write(found.arena.allocator(), found.engine, &.{}, .{ .about = question[0] });
        if (std.mem.indexOf(u8, text, question[1]) != null) continue;
        missed += 1;
        std.debug.print("\"{s}\" does not name {s}:\n{s}\n", .{ question[0], question[1], text });
    }
    try testing.expectEqual(@as(usize, 0), missed);
}

test "how_to: answers stay under the ceiling" {
    var found = try Found.init();
    defer found.deinit();
    for (mined) |question| {
        const text = try answer.write(found.arena.allocator(), found.engine, &.{}, .{ .about = question.ask });
        try testing.expect(text.len <= answer_budget.ceiling);
        try testing.expect(std.unicode.utf8ValidateSlice(text));
    }
}

/// What the engine does not have, as a person asks for it, and the word the
/// answer must own up to. One the docs have in passing is among them ("a motor
/// over USB and Bluetooth").
const absent = [_]struct { ask: []const u8, word: []const u8 }{
    .{ .ask = "webcam face tracking", .word = "webcam" },
    .{ .ask = "gps position of the player", .word = "gps" },
    .{ .ask = "connect two phones over bluetooth", .word = "bluetooth" },
};

/// A button that tells a script something, as an agent asks for it: `ui_click` itself, before
/// anything about it. An agent that found the row action `emit_event` first wired three screens
/// with it, and no script heard one.
const pressed = [_][]const u8{
    "a button starts the game",
    "button to a script",
    "emit_event from a screen",
    "call a function when a button is clicked",
    "a menu button runs Lua",
    "know in a script which button was pressed on a screen",
};

test "how_to: a button that tells a script something is ui_click, first" {
    var found = try Found.init();
    defer found.deinit();
    var wrong: usize = 0;
    for (pressed) |ask| {
        const text = try answer.write(found.arena.allocator(), found.engine, &.{}, .{ .about = ask });
        const first = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
        if (std.mem.indexOf(u8, first, "ui_click") != null) continue;
        wrong += 1;
        std.debug.print("\"{s}\" answers: {s}\n", .{ ask, first });
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

/// What it does not have and people ask for so often that a row or a fact says
/// so (`project/features.zig`, `project/facts.zig`): the first answer, with the no
/// in it.
const denied = [_]struct { ask: []const u8, says: []const u8 }{
    .{ .ask = "vr headset support", .says = "No: zigame does not draw for a headset" },
    .{ .ask = "unlock a steam achievement", .says = "achievements, friends, cloud saves, ads and purchases inside a game are not in zigame" },
    .{ .ask = "in app purchases", .says = "purchases inside a game are not in zigame" },
    .{ .ask = "voice chat between players", .says = "No accounts, lobbies, matchmaking, leaderboards or chat" },
    .{ .ask = "export to ios", .says = "No app for iPhone or Android" },
    .{ .ask = "nintendo switch build", .says = "No: a game made with zigame runs on" },
    .{ .ask = "does it have split screen", .says = "there is no split screen" },
};

test "how_to: what people ask for and zigame has not is denied in the first answer" {
    var found = try Found.init();
    defer found.deinit();
    var wrong: usize = 0;
    for (denied) |question| {
        const text = try answer.write(found.arena.allocator(), found.engine, &.{}, .{ .about = question.ask });
        const first = text[0 .. std.mem.indexOf(u8, text, "\n2. ") orelse text.len];
        if (std.mem.indexOf(u8, first, question.says) != null) continue;
        wrong += 1;
        std.debug.print("\"{s}\" answers: {s}\n", .{ question.ask, text[0..@min(text.len, 600)] });
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "how_to: what the engine does not have is said first, with the nearest it has" {
    var found = try Found.init();
    defer found.deinit();
    var wrong: usize = 0;
    for (absent) |question| {
        const text = try answer.write(found.arena.allocator(), found.engine, &.{}, .{ .about = question.ask });
        const first = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
        if (std.mem.startsWith(u8, first, "The engine has no") and std.mem.indexOf(u8, first, question.word) != null) continue;
        wrong += 1;
        std.debug.print("\"{s}\" answers: {s}\n", .{ question.ask, first });
    }
    // And never of a thing it has.
    for (mined) |question| {
        const text = try answer.write(found.arena.allocator(), found.engine, &.{}, .{ .about = question.ask });
        if (!std.mem.startsWith(u8, text, "The engine has no")) continue;
        wrong += 1;
        std.debug.print("\"{s}\" answers: {s}\n", .{ question.ask, text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len] });
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "how_to: who wants light around corners is led to bounced_light, with what it is" {
    var found = try Found.init();
    defer found.deinit();
    var wrong: usize = 0;
    for (around_corners) |question| {
        const text = try answer.write(found.arena.allocator(), found.engine, &.{}, .{ .about = question.ask });
        const led = std.mem.indexOf(u8, text, "bounced_light") != null and std.mem.indexOf(u8, text, "without lightmaps or a ray tracing card") != null;
        if (led and !std.mem.startsWith(u8, text, "The engine has no")) continue;
        wrong += 1;
        std.debug.print("\"{s}\" answers:\n{s}\n", .{ question.ask, text });
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

/// What is made with one setting of a component that does much else, as a person
/// asks for it, and that setting.
const settings = [_]struct { ask: []const u8, name: []const u8 }{
    .{ .ask = "make a cave", .name = "`cuts_terrain`" },
    .{ .ask = "dig a hole", .name = "`cuts_terrain`" },
    .{ .ask = "a tunnel through a hill", .name = "`cuts_terrain`" },
    .{ .ask = "cave in a landscape", .name = "`cuts_terrain`" },
    .{ .ask = "trees you can't walk through", .name = "`solid`" },
    .{ .ask = "tree collision", .name = "`solid`" },
    .{ .ask = "a forest you can bump into", .name = "`solid`" },
    .{ .ask = "solid trees", .name = "`solid`" },
};

test "how_to: ground to dig in and trees that stop a body are found in plain words, with the setting that makes them" {
    var found = try Found.init();
    defer found.deinit();
    var missed: usize = 0;
    for (settings) |question| {
        const text = try answer.write(found.arena.allocator(), found.engine, &.{}, .{ .about = question.ask });
        if (std.mem.indexOf(u8, text, question.name) != null) continue;
        missed += 1;
        std.debug.print("\"{s}\" does not lead to {s}:\n{s}\n", .{ question.ask, question.name, text });
    }
    try testing.expectEqual(@as(usize, 0), missed);
}

test "how_to: a thing asked for by its name is the first answer" {
    var found = try Found.init();
    defer found.deinit();
    var wrong: usize = 0;
    for ([_][]const knowhow.Entry{ found.engine.index.entries, found.engine.about.index.entries }) |entries| for (entries) |*entry| {
        if (entry.kind == .doc) continue;
        var one: std.heap.ArenaAllocator = .init(testing.allocator);
        defer one.deinit();
        const text = try answer.write(one.allocator(), found.engine, &.{}, .{ .about = entry.name() });
        try testing.expect(text.len <= answer_budget.ceiling);
        const first = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
        if (std.mem.indexOf(u8, first, entry.name()) != null) continue;
        // `get_velocity(entity) / .velocity(entity)`: named in its short form.
        const short = entry.name()[std.mem.lastIndexOfScalar(u8, entry.name(), '.') orelse 0 ..];
        if (entry.kind == .lua and std.mem.indexOf(u8, first, short) != null) continue;
        wrong += 1;
        std.debug.print("{s} {s} answers: {s}\n", .{ entry.kind.label(), entry.name(), text[0..@min(text.len, 160)] });
    };
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "how_to: a family lists its functions, a field answers itself, and the same question reads the same twice" {
    var found = try Found.init();
    defer found.deinit();
    const arena = found.arena.allocator();
    const cases = [_]struct { ask: []const u8, says: []const []const u8 }{
        .{ .ask = "zigame.ui", .says = &.{ "zigame.ui.show", "zigame.ui.hide", "zigame.ui.set_focus" } },
        .{ .ask = "zigame.ui.", .says = &.{"zigame.ui.show"} },
        .{ .ask = "photo mode", .says = &.{"zigame.photo.take"} },
        .{ .ask = "save a picture", .says = &.{"zigame.photo.take"} },
        .{ .ask = "zigame.photo", .says = &.{ "zigame.photo.take", "zigame.photo.open_folder" } },
        .{ .ask = "t.", .says = &.{ "t.press", "t.expect" } },
        .{ .ask = "t", .says = &.{"t.press"} },
        .{ .ask = "self", .says = &.{"self:get"} },
        .{ .ask = "FollowCamera.distance", .says = &.{ "FollowCamera", "distance" } },
        .{ .ask = "FollowCamera, Door", .says = &.{ "FollowCamera", "Door" } },
    };
    var wrong: usize = 0;
    for (cases) |case| {
        const text = try answer.write(arena, found.engine, &.{}, .{ .about = case.ask });
        for (case.says) |name| if (std.mem.indexOf(u8, text, name) == null) {
            wrong += 1;
            std.debug.print("\"{s}\" does not say {s}: {s}\n", .{ case.ask, name, text[0..@min(text.len, 300)] });
        };
        try testing.expectEqualStrings(text, try answer.write(arena, found.engine, &.{}, .{ .about = case.ask }));
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "how_to: what is asked of something else does not lead to the effects" {
    var found = try Found.init();
    defer found.deinit();
    const asks = [_][]const u8{
        // `[, options]` in a signature answered it: "one hand" also stands for an option.
        "play the game with one hand",
        "play the game from the start",
        "play the last level again",
        "play a sound when a door opens",
        "play music in the menu",
        "play an animation when the player jumps",
        "play a cut scene",
        "play with two players",
        // An effect has a colour, a size and a speed as well.
        "change the color of an object",
        "change the colour of a wall",
        "make the enemy bigger",
        "make the player faster",
        "aim at the enemy",
        "aim by tilting the controller",
    };
    var wrong: usize = 0;
    for (asks) |ask| for (try found.top(ask)) |hit| {
        if (!isHit(hit.entry, &effect_answers) and !std.mem.startsWith(u8, hit.entry.name(), "zigame.effects.")) continue;
        wrong += 1;
        std.debug.print("\"{s}\" got [{s} {s} {d:.1}]\n", .{ ask, hit.entry.kind.label(), hit.entry.name(), hit.score });
    };
    try testing.expectEqual(@as(usize, 0), wrong);
    // What sets how much effects may shake must not be taken for what shakes.
    try testing.expectEqualStrings("zigame.camera.shake", (try found.top("make the screen shake"))[0].entry.name());
}
