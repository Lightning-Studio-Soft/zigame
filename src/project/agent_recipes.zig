//! **The recipe sections of the project's agent guide** ("The
//! project teaches the agent"; docs/PROJECT_FORMAT.md → "The agent guide").
//!
//! One recipe per feature — behaviours, screens, prefabs, publish — each saying
//! what the feature IS, the doors that drive it (MCP tool and command line),
//! one worked example in call order, and how to verify it. The words come from
//! the engine itself wherever the engine already has them, so they cannot
//! drift from what the person sees:
//!
//! - a component group is the registry's `ComponentMeta.category` — the
//!   drawer's Add-component groups;
//! - a reaction row's columns are the row descriptor's own dropdown values and
//!   tooltips, and what `target` and `value` hold per action is
//!   `components/reaction_columns.zig` — the drawer's row editor's answers;
//! - a tool's line is the first sentence of its own `api.tools` description,
//!   and its command-line door is its row in `cli/args.zig`'s usage table;
//! - a publish target is `publish_settings.Target` with its label and itch.io
//!   channel.
//!
//! What is hand-written is the concept prose and the examples, and every name
//! in them is checked: `agent_recipes_tests.zig` fails when a tool, a command,
//! a component or a field named here does not exist, when an example's JSON
//! is not what the tool or the registry accepts, and when the recipes outgrow
//! their budget; `mcp/agent_recipes_tool_tests.zig` runs every example through
//! the real tool handlers on a fresh project.
//!
//! Pure: no I/O, no allocation beyond the writer's (the web tier compiles it).
const std = @import("std");
const components = @import("../components/mod.zig");
const component_meta = @import("../ecs/component_meta.zig");
const reactions = @import("../components/reactions.zig");
const reaction_columns = @import("../components/reaction_columns.zig");
const ops_api = @import("../ops/api.zig");
const cli_args = @import("../cli/args.zig");
const publish_settings = @import("publish_settings.zig");
const agent_files = @import("agent_files.zig");
const moves_format = @import("../fighting/moves_format.zig");

/// One call in an example: a tool and its arguments.
pub const Step = struct {
    /// An MCP tool (`api.tools`).
    tool: []const u8,
    /// Its arguments as JSON; empty means none.
    args: []const u8 = "",
    /// A few words on what the step is for, printed after it.
    note: []const u8 = "",
    /// Whether the end-to-end test runs this step on a fresh project. False only
    /// for a step that needs what a test does not have (a GPU for `screenshot`)
    /// or that must not happen in one (`publish` builds a release).
    runs: bool = true,
};

/// A file an example writes whole: a screen (a scene file of its own), a
/// fighter's moves, a script, a play test. Its tests load each as what its path
/// says it is.
pub const FileExample = struct {
    /// Project-relative path.
    path: []const u8,
    /// The whole file.
    text: []const u8,
    /// The file the engine writes into every project that this is a copy of:
    /// the recipe names it in place of printing the text.
    copy_of: []const u8 = "",
};

/// A generated part a recipe carries besides its doors.
pub const Extra = enum {
    none,
    /// The reaction row table: the columns and what `target`/`value` hold per action.
    reactions,
    /// The publish targets with their labels and itch.io channels.
    publish_targets,
};

/// Bytes a recipe file may take unless its entry says otherwise
/// (`Recipe.budget`; `agent_recipes_tests` holds every file to its own).
pub const default_budget_bytes: usize = 5 * 1024;

/// One feature, as the guide teaches it.
pub const Recipe = struct {
    /// A stable key: `behaviours`, `screens`, `prefabs`, `publish`. Also the
    /// recipe's file name (`.zigame/recipes/<key>.md`).
    key: []const u8,
    /// The heading.
    title: []const u8,
    /// The guide index's line on when to read it: one line, no full stop
    /// needed ("before a title, a HUD or a pause menu").
    when: []const u8 = "",
    /// Bytes this recipe's file may take: read in full when a step needs it.
    budget: usize = default_budget_bytes,
    /// What the feature is, in a few sentences.
    intro: []const u8,
    /// The Add-component category whose components this recipe is about.
    category: ?[]const u8 = null,
    /// The generated part, if any.
    extra: Extra = .none,
    /// The tools that drive it, listed with their own words and CLI door.
    tools: []const []const u8,
    /// Command lines with no tool of their own (each parses as `zigame` argv).
    commands: []const []const u8 = &.{},
    /// Files the example writes, before its first call.
    files: []const FileExample = &.{},
    /// The worked example, in call order. Ids are what a fresh `empty`
    /// project answers; the text says to use the ones the calls answer.
    example: []const Step,
    /// How to verify it, in call order.
    verify: []const Step,
    /// Anything the recipe must still say, after the verification.
    outro: []const u8 = "",
};

/// Where an example's file from outside the project sits: the folder the
/// agent downloaded a kit into. `mcp/agent_recipes_tool_tests.zig` fills it
/// with a scratch folder holding stand-ins of the files the steps name.
pub const download_placeholder = "<download>";

/// The import sidecar the real-game recipe shows for a model exported in
/// centimetres (docs/ASSETS.md -> "Import settings"); its test parses it.
pub const model_sidecar_example = "{\"scale\": 0.01}";

/// The native recipe's `src/root.zig`: a component and the system that moves
/// every entity carrying it (`mcp/agent_recipes_tool_tests.zig` builds it).
pub const native_example =
    \\const zigame = @import("zigame");
    \\
    \\pub const Drift = struct {
    \\    velocity: zigame.Vec = .{ 0, 0, 1, 0 },
    \\
    \\    pub const component = zigame.describe(@This(), .{
    \\        .name = "Drift",
    \\        .category = "Motion",
    \\        .description = "Moves the entity at a steady velocity while playing.",
    \\    }, &.{
    \\        .{ .name = "velocity", .display_name = "Velocity", .field_type = .vec3, .tooltip = "Metres per second." },
    \\    });
    \\};
    \\
    \\pub const components = .{Drift};
    \\pub const systems = .{zigame.system("drift", drift)};
    \\
    \\fn drift(ctx: *zigame.Context) void {
    \\    const dt: zigame.Vec = @splat(ctx.dt());
    \\    for (ctx.query(Drift)) |entity| {
    \\        const state = ctx.get(entity, Drift) orelse continue;
    \\        const transform = ctx.get(entity, zigame.Transform) orelse continue;
    \\        transform.position += state.velocity * dt;
    \\    }
    \\}
    \\
;

/// The recipes, in the order the guide prints them.
pub const all = [_]Recipe{
    .{
        // The first
        // hour's first turn ("a top-down game where I'm a fox collecting
        // mushrooms in a forest") asked two cards of questions, planned for
        // 15 minutes, raised about 40 approval cards (curl, unzip, Python, web
        // searches and fetches) and showed its first look after 25 min 55 s
        // and $7.68. Every call here raises no card (`agent_recipes_tests`
        // holds it to `agent/api.zig`'s allowlist) but the one question.
        .key = "first_look",
        .title = "A first look in minutes, from a first idea",
        .when = "first, for a first idea in a fresh project: a playable first version, then one question",
        .budget = 6 * 1024,
        .intro =
        \\For a first idea ("a fox collecting mushrooms in a forest"): a playable first version
        \\in two or three minutes, shown, then ONE question. The person watches the preview all
        \\along, so do not ask first — unless the idea is too vague to start; then one
        \\`ask_person` card with one question.
        \\
        \\1. **Something to look at in your first answer**, once `list_entities` has said what is
        \\   there: the sky and the light (`set_environment`) and one `place` with a row for the
        \\   ground, the player and each thing around them. From then on a thing goes into the
        \\   scene the moment it exists, never all of it at the end.
        \\2. **Only the engine's own pieces.** No web search, downloads, shell, Python or Blender
        \\   scripts: those ask. Retune the template's own (camera, ground, walls, pickups) with
        \\   `set_component`; `destroy` a piece the idea has no use for. The rest is primitives
        \\   (`cube`, `sphere`, `cylinder`, `cone`, `plane`) in a preset or `#rrggbb` colour.
        \\   Project edits (`destroy`, `rename`, `transform`, `place`, `make_prefab`,
        \\   `save_scene`) raise no card: Undo takes them back. The style (`set_art_style`)
        \\   waits for the full pass.
        \\3. **The loop, in one go**: the player (`PlayerController`, `CharacterBody`, a `Tag` the
        \\   pickups name), pickups (`Collectible` with a `variable` and a `sound`), a count on
        \\   screen (`Variables`, a `Label` showing `{mushrooms}`), a camera that follows
        \\   (`FollowCamera`); `make_sound` for the pickup, `make_music` for a loop.
        \\4. **Check it**: one `play_look` plays, presses and pictures it: read what happened, look
        \\   at the pictures; `check`; `checkpoint`.
        \\5. **Show it** in three lines: what it is, the keys, what is a stand-in.
        \\6. **Then ONE `ask_person` card, "What next?"**: the full art and asset pass first and
        \\   recommended (the recipe **real_game**: its questions, then real
        \\   models, sky and sound), more gameplay, or their own direction (Other). End the turn
        \\   there.
        ,
        .tools = &.{ "list_entities", "place", "spawn", "make_sound", "make_music", "play_look", "ask_person" },
        .example = &.{
            .{ .tool = "place", .args = "{\"entities\":[{\"name\":\"Ground\",\"scale\":[2,1,2],\"components\":{\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"#4a7a3a\"},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"box\",\"size\":[10,0.5,10],\"offset\":[0,-0.5,0]}}},{\"name\":\"Fox\",\"position\":[0,0.45,0],\"scale\":[0.6,0.9,0.6],\"components\":{\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"orange\"},\"Tag\":{\"value\":\"player\"},\"CharacterBody\":{\"radius\":0.3,\"height\":0.9},\"PlayerController\":{\"preset\":\"top_down\",\"speed\":5}}},{\"name\":\"Tree\",\"position\":[-3,1,-2],\"scale\":[1,2,1],\"components\":{\"MeshRenderer\":{\"mesh\":\"cone\",\"material\":\"green\"},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"box\",\"size\":[0.5,1,0.5]}}},{\"name\":\"Mushroom\",\"position\":[2.5,0.3,0],\"scale\":[0.4,0.4,0.4],\"components\":{\"MeshRenderer\":{\"mesh\":\"sphere\",\"material\":\"red\"},\"Collectible\":{\"variable\":\"mushrooms\",\"sound\":\"assets/sounds/pickup.wav\"}}},{\"name\":\"Game\",\"components\":{\"Variables\":{\"vars\":[{\"name\":\"mushrooms\",\"kind\":\"number\",\"number\":0}]},\"Label\":{\"text\":\"Mushrooms: {mushrooms}\",\"size\":32,\"offset\":[24,24]}}}]}", .note = "ids 2 to 6; more trees and mushrooms, a row each" },
            .{ .tool = "set_environment", .args = "{\"preset\":\"sunset\"}", .note = "in the same message" },
            .{ .tool = "make_sound", .args = "{\"preset\":\"pickup\"}", .note = "assets/sounds/pickup.wav" },
            .{ .tool = "make_music", .args = "{\"mood\":\"playful\",\"bars\":8}", .note = "assets/music/playful.wav" },
            .{ .tool = "spawn", .args = "{\"name\":\"Music\",\"components\":{\"Music\":{\"track\":\"assets/music/playful.wav\",\"volume\":0.5}}}" },
            .{ .tool = "set_component", .args = "{\"entity\":0,\"component\":\"Transform\",\"fields\":{\"position\":[0,10,6],\"rotation\":[-0.5,0,0,0.8660254]}}", .note = "the camera, looking down" },
            .{ .tool = "set_component", .args = "{\"entity\":0,\"component\":\"FollowCamera\",\"fields\":{\"target\":3,\"preset\":\"top_down\"}}" },
        },
        .verify = &.{
            .{ .tool = "play_look", .args = "{\"moments\":[{\"name\":\"the start\",\"frames\":1},{\"name\":\"at the mushroom\",\"input\":\"right:30\",\"frames\":45}]}", .note = "mushrooms went to 1: the loop works; two pictures of the player's view: is it readable?" },
            .{ .tool = "check" },
            .{ .tool = "checkpoint", .args = "{\"summary\":\"First look: a fox collecting mushrooms\"}" },
            .{ .tool = "ask_person", .args = "{\"questions\":[{\"question\":\"What next?\",\"header\":\"Next\",\"options\":[{\"label\":\"Full art pass\",\"description\":\"Real models, sky, sound and screens; a few questions first\",\"recommended\":true},{\"label\":\"More gameplay\",\"description\":\"Enemies, a goal, a timer, more levels\"}]}]}", .note = "the one question; Other is their own direction", .runs = false },
        },
        .outro =
        \\The full pass replaces every stand-in; this layout can be its greybox.
        ,
    },
    .{
        // The process every other recipe is a step of (docs/GAME_QUALITY.md,
        // the 2026-10-10 baseline's shortfall 9), and the person directs it.
        // The standing
        // instructions (`editor/agent_session.renderSystemPrompt`) point here
        // by title. The Look pass (fox run 5, 2026-10-18): asked for cel anime
        // made in Blender, the agent scored 24 sounds and showed a primitive
        // greybox before one model, and it was stopped there — so the
        // hero and one piece of the world come first, shown and agreed, and
        // the passes run in the plan's order. Ask names every art style (a
        // test holds it to `art_styles.looks`), Score names the made sounds.
        // Half a KiB more than its nine passes need: which of them run side by side.
        .key = "real_game",
        .title = "A real game, from a description",
        .when = "after the first look: the full art pass, a level or a big change — the passes, in order, and the bar",
        .budget = 7 * 1024 + 512,
        .intro =
        \\The person directs the build; the bar is a game a player would choose, set beside shipped
        \\games in its genre — never a scene that renders. Build in passes, **in the plan's order**;
        \\each ends playable, with a `checkpoint`, so a turn that stops early still leaves a game.
        \\No sound, screens or level before the look is approved. A thing goes into the scene the
        \\moment it exists: they watch.
        \\
        \\1. **Ask** first, before reading the project, with `ask_person`: four questions a card,
        \\   the one you recommend first, on what the description left open that changes the
        \\   result: one level or several, and how long; the art style (realistic, low poly, toon,
        \\   cel anime, comic, pixel art, painterly, retro CRT); the assets: made for this game
        \\   (Blender, synthesised sound), a CC0 kit or a mix; the music; the camera and controls.
        \\   Never assume a choice that matters; decide the small things and say so. If they say
        \\   "just build it", don't ask.
        \\2. **Design**, in `DESIGN.md`: their answers under "Decisions" (theirs to edit), the core
        \\   loop, what makes it fun, how it is won and lost; an art direction — 4–6 colours, 2–3
        \\   real games as references; these passes as the plan. Show the plan and ask to start.
        \\3. **Look**, before any layout: at once the style (`set_art_style`: what follows wears
        \\   it), a sky and light (`set_environment`) and a ground; then the hero (the player
        \\   character) and ONE piece of the world (a platform, a tree, a house) from their source —
        \\   made (the Art recipe: a stage's `spawn`), from the kit, or both. Look at them:
        \\   `blender_render` with `views` three_quarter and turntable, or a `screenshot`.
        \\   Judge them beside your references, show them, and `ask_person` "Is this the
        \\   look?" Change them until the answer is yes.
        \\4. **Greybox** the play space only after that yes: the approved pieces where they exist,
        \\   primitives elsewhere, many at once with `place` (a `group` a kind; placing it again
        \\   replaces it); play it start to finish. A greybox you show is labelled
        \\   "layout only — the art comes in pass N" (N: Dress in your plan).
        \\5. **Dress**: everything else, in the approved look — a CC0 kit (Kenney, Quaternius,
        \\   KayKit, Poly Haven) or models you make (the Art recipe); every primitive's `mesh` becomes
        \\   a model; props and depth. One call per kit: `fetch_asset` with its URL or
        \\   `import_assets` for files and zips on disk, with `license` and `source` (`CREDITS.md` is
        \\   made from them). To size a model's every use, pass `fit_height` or set
        \\   `assets/models/<file>.import.json` to `
        ++ model_sidecar_example ++
            \\`.
            \\6. **Light**: the `Environment` — an HDRI sky, the sun matched to it (`hdri_rotation`),
            \\   fog for depth; a restrained `PostProcess` (`ssr` where a floor, water or metal is
            \\   glossy: it mirrors the screen).
            \\7. **Score**: `Music`; a sound for every action, pickup, hit and failure (`play_sound`
            \\   rows, `AudioSource`); made ones from `make_sound` and `make_music`.
            \\8. **Feel**: `FollowCamera` (a fixed camera or a light: `aim` it); `PlayerController`
            \\   tuned by playing; `HitFlash`, a sound and `rumble` (`hit`) on every hit; a `ParticleEmitter`
            \\   where it happens (its spark or puff from `make_texture`); `Animator` clips.
            \\9. **The loop**: menus, levels, progress (the finished-game recipe); keys and pad.
            \\
            \\**After every pass**: pictures from the player's view (`play_look`), what changed and what
            \\is next, then `ask_person` whether to go on.
            \\
            \\**Side by side**: after the yes to the look, `checkpoint`, tell the person what runs where,
            \\and start a lane at once for each: the layout (4); scenery and props (5: models, prefabs);
            \\sound and music (7); menus and screens (9). Merge each when it is done (`merge_lane`: one
            \\checkpoint Undo takes back; a conflict writes nothing and is named, for `take` or
            \\`choices`), then dress the layout, light and feel on the main copy. Not for a small game or
            \\a machine short of memory: every lane runs an engine.
        ,
        // The question and the render are the doors this process adds; every
        // other tool it names is in its steps, its example and the bar.
        .tools = &.{ "ask_person", "blender_render" },
        // In pass order: the look (the style, the hero, one piece, a look at
        // them, the question), then the light, the score and the feel.
        .example = &.{
            .{ .tool = "set_art_style", .args = "{\"style\":\"anime\"}", .note = "Look: the style they picked; what follows wears it" },
            .{ .tool = "set_environment", .args = "{\"preset\":\"sunset\"}", .note = "light and sky first" },
            .{ .tool = "import_assets", .args = "{\"paths\":[\"" ++ download_placeholder ++ "/fox.glb\",\"" ++ download_placeholder ++ "/island.glb\",\"" ++ download_placeholder ++ "/sunset_puresky_2k.hdr\",\"" ++ download_placeholder ++ "/hurt.wav\",\"" ++ download_placeholder ++ "/theme.ogg\"],\"license\":\"CC0\",\"source\":\"Kenney\"}", .note = download_placeholder ++ ": the kit on disk, in one call" },
            .{ .tool = "spawn", .args = "{\"name\":\"Player\",\"components\":{\"Transform\":{\"position\":[0,0.5,0]},\"MeshRenderer\":{\"mesh\":\"assets/models/fox.glb\"},\"HitFlash\":{}}}", .note = "the hero: id 3" },
            .{ .tool = "spawn", .args = "{\"name\":\"Island\",\"components\":{\"Transform\":{\"position\":[0,-1,0]},\"MeshRenderer\":{\"mesh\":\"assets/models/island.glb\"}}}", .note = "one piece of the world" },
            .{ .tool = "screenshot", .note = "the hero on the piece, in the look", .runs = false },
            .{ .tool = "ask_person", .args = "{\"questions\":[{\"question\":\"Is this the look?\",\"header\":\"Look\",\"options\":[{\"label\":\"Yes, lay out the level\",\"description\":\"Build on these pieces\",\"recommended\":true},{\"label\":\"Change it\",\"description\":\"Say what to change\"}]}]}", .note = "nothing more is built before a yes", .runs = false },
            .{ .tool = "set_environment", .args = "{\"environment\":{\"sky\":\"hdri\",\"hdri\":\"assets/skies/sunset_puresky_2k.hdr\",\"fog\":\"linear\",\"fog_start\":30,\"fog_end\":120}}", .note = "Light: a low warm sun, haze for depth" },
            .{ .tool = "set_component", .args = "{\"entity\":0,\"component\":\"PostProcess\",\"fields\":{\"bloom\":0.15,\"vignette\":0.2,\"fxaa\":true}}" },
            .{ .tool = "spawn", .args = "{\"name\":\"Music\",\"components\":{\"Music\":{\"track\":\"assets/sounds/theme.ogg\",\"volume\":0.6,\"fade_in\":2}}}", .note = "Score" },
            .{ .tool = "set_component", .args = "{\"entity\":3,\"component\":\"Health\",\"fields\":{\"reactions\":[{\"on\":\"hit\",\"do\":\"set_field\",\"target\":\"HitFlash.strength\",\"value\":\"1\"},{\"on\":\"hit\",\"do\":\"play_sound\",\"target\":\"assets/sounds/hurt.wav\"}]}}", .note = "Feel: a hit flashes and sounds" },
            .{ .tool = "set_component", .args = "{\"entity\":0,\"component\":\"FollowCamera\",\"fields\":{\"target\":3,\"damping\":6,\"look_ahead\":1.5}}" },
        },
        .verify = &.{
            .{ .tool = "play_look", .args = "{\"moments\":[{\"name\":\"the start\",\"frames\":30,\"perf\":true},{\"name\":\"running\",\"input\":\"right:hold\",\"frames\":60}]}", .note = "judge both pictures against the bar" },
            .{ .tool = "check", .note = "names a missing model or sky" },
            .{ .tool = "checkpoint", .args = "{\"summary\":\"Dressed, lit and scored\"}" },
        },
        .outro =
        \\**The bar.** Before done, tick every line with its evidence; say which fall short.
        \\
        \\- [ ] **Looks made**: one style, palette and scale; textured models, no primitive in view;
        \\  props and depth; light with a mood; characters animate; effects where things happen.
        \\  Evidence: a `screenshot` from the player's view beside your references.
        \\- [ ] **Sounds made**: music; a sound on every action, pickup, hit and failure. Evidence:
        \\  `events` with kind `audio_play` after a playthrough.
        \\- [ ] **A whole game**: title, a goal clear in seconds, win or lose, play again; keys and
        \\  pad. Evidence: a `tests/*.lua` play test walking the loop (`run_tests`).
        \\- [ ] **Feels good**: the camera frames the action; feedback on every hit, pickup and
        \\  failure. Evidence: `play_look` pictures mid-action.
        \\- [ ] **Holds attention** for its length, and ramps. Evidence: a full run's time in frames.
        \\- [ ] **Runs**: `check` clean, `get_perf` within budget (many things moving: one
        \\  `zigame.world.set_many` a step, not a `set` each). Evidence: both answers.
        ,
    },
    .{
        // A person after run 4 (2026-10-14): "this tool needs to help a
        // player get to a finished game, not just a prototype". The standing
        // instructions point here by title.
        .key = "finished_game",
        .title = "A finished game: menus, levels, progression",
        .when = "before the menus, levels, progress, options and credits (the last pass)",
        .intro =
        \\A game a person plays through has a title (Play, Levels, Options, Credits, Quit), a pause
        \\menu (Resume, Restart, Options, Quit to menu), game over (Retry, Menu), level complete
        \\(Next, Retry, Menu) and an end. The engine carries the flow, so each button is ONE row:
        \\
        \\- The start scene holds what lasts: `Variables`, `Screens`, a camera, and a `Levels` list.
        \\  Each level is a scene loaded under it (`create_scene`) with its own player, camera and a
        \\  goal `Trigger` whose row is `complete_level`.
        \\- `start_level` (a name, a number, `next`, `current`; empty continues) swaps the level in,
        \\  takes the menus down and shows `hud_screen`; `complete_level` records the time and the
        \\  `score_variable`, opens the next level and shows `complete_screen` (`finished_screen`
        \\  after the last); `leave_level` shows `menu_screen`. `Levels` rows on the custom event
        \\  `level_started` reset a level's variables.
        \\- Progress (open levels, best time, best score) and the player's options live beside the
        \\  saves and survive quitting; a play test starts from none.
        \\- `LevelSelect`, `Setting` (`volume.<bus>`, `fullscreen`) and `Credits` (from
        \\  `credits.json`) fill themselves in; `{level.name}`, `{level.time}`, `{level.best_time}`
        \\  show in any text. `ui_back` closes a menu opened over another.
        \\- Every player's needs: buttons that `show_screen` `controls` and `accessibility` (the
        \\  engine's own pages), `set_input_map` with `controls` for what the first one lists,
        \\  `{action:jump}` where a line names a button, `subtitles` for a voice. `check` names what
        \\  is missing, `check_colorblind` what looks alike in a screenshot.
        \\- One button for two things: `trigger` in `set_input_map` (`tap`, `hold`, `double_tap`,
        \\  `combo`), and `contexts` (on foot, driving) that an `InputContext` or an `enter_context`
        \\  row turns on. `player_settings` says under `now` why one does not come.
        \\- The `platformer_game` template starts with all of it.
        ,
        .category = "Game",
        .tools = &.{ "start_level", "get_progress", "reset_progress", "create_scene", "show_screen", "run_tests" },
        .commands = &.{ "zigame progress . ls", "zigame new my-game --template platformer_game" },
        .files = &.{.{
            .path = "ui/levels.json",
            .text =
            \\{"zigame_scene": 1, "entities": [
            \\  {"id": 0, "name": "Levels", "parent": null, "components": {"Screen": {"name": "levels", "order": 300}}},
            \\  {"id": 1, "name": "Column", "parent": 0, "components": {"Panel": {"layout": "column", "gap": 24,
            \\    "size": [100, 100], "width_mode": "percent", "height_mode": "percent"}}},
            \\  {"id": 2, "name": "List", "parent": 1, "components": {"LevelSelect": {"size": [560, 0]}}},
            \\  {"id": 3, "name": "Back", "parent": 1, "components": {"Button": {"label": "Back",
            \\    "reactions": [{"on": "click", "do": "hide_screen"}]}}}
            \\]}
            ,
        }},
        .example = &.{
            .{ .tool = "create_scene", .args = "{\"path\":\"scenes/level1.json\"}" },
            .{ .tool = "create_scene", .args = "{\"path\":\"scenes/level2.json\"}", .note = "then a player, a camera and a goal in each" },
            .{ .tool = "spawn", .args = "{\"name\":\"Game\",\"components\":{\"Variables\":{\"vars\":[{\"name\":\"coins\",\"number\":0}]},\"Screens\":{\"screens\":[{\"name\":\"levels\",\"path\":\"ui/levels.json\"}]},\"Levels\":{\"levels\":[{\"name\":\"Meadow\",\"scene\":\"scenes/level1.json\"},{\"name\":\"Canyon\",\"scene\":\"scenes/level2.json\"}],\"score_variable\":\"coins\"}}}" },
            .{ .tool = "show_screen", .args = "{\"name\":\"levels\"}", .note = "Meadow open, Canyon locked" },
        },
        .verify = &.{
            .{ .tool = "play" },
            .{ .tool = "start_level", .args = "{\"level\":\"1\"}" },
            .{ .tool = "run_lua", .args = "{\"code\":\"zigame.levels.complete()\"}", .note = "what the goal's row does" },
            .{ .tool = "step", .args = "{\"frames\":1}" },
            .{ .tool = "get_progress", .note = "Meadow completed with its time; Canyon open" },
            .{ .tool = "stop" },
            .{ .tool = "check", .note = "a Levels row naming a missing scene is an error" },
            .{ .tool = "checkpoint", .args = "{\"summary\":\"Two levels with a level select\"}" },
        },
        .outro =
        \\Play-test the whole loop: `t.start_game()`, `t.press("ui_accept")`, `t.level()`,
        \\`t.progress()`, `t.screen("hud")` (`.zigame/TESTING.md`).
        ,
    },
    .{
        .key = "behaviours",
        .title = "Behaviours: things that act with no script",
        .when = "before a pickup, door, timer, spawner, moving platform or any reaction row",
        // The reaction table is generated (every action's target and value): 6.6 KB.
        .budget = 6 * 1024 + 640,
        .intro =
        \\A behaviour is a component that acts while the scene plays. Add one with
        \\`set_component` or `spawn`; what happens NEXT is its `reactions` table. Script only
        \\what the rows cannot say (`zigame.on` hears the same events). Many entities or a
        \\formula (every enemy twice as fast): one `run_lua` chunk (rows are lists of tables; a
        \\failed chunk changes nothing).
        \\A `CharacterBody` rides a `Mover` platform (kinematic `RigidBody` + `Collider`) by
        \\itself: never add its motion in a script.
        ,
        .category = "Behaviour",
        .extra = .reactions,
        .tools = &.{ "set_component", "spawn", "get_schema", "set_variable", "get_variables", "events", "eval" },
        .commands = &.{ "zigame events . --kind variable_changed", "zigame test ." },
        .example = &.{
            .{ .tool = "spawn", .args = "{\"name\":\"Game\",\"components\":{\"Variables\":{\"vars\":[{\"name\":\"score\",\"number\":0,\"description\":\"Points from goals\"}]}}}", .note = "one Variables per scene; if get_variables lists some, set_variable with declare adds a row" },
            .{ .tool = "spawn", .args = "{\"name\":\"Banner\",\"components\":{\"Label\":{\"text\":\"\",\"size\":48,\"anchor\":\"top\"}}}", .note = "where show_text writes" },
            .{ .tool = "spawn", .args = "{\"name\":\"Goal\",\"components\":{\"Transform\":{\"position\":[0,0,0]},\"Trigger\":{\"size\":[1,1,1],\"once\":true,\"reactions\":[{\"on\":\"enter\",\"do\":\"add_to_variable\",\"target\":\"score\",\"value\":\"10\"},{\"on\":\"enter\",\"do\":\"show_text\",\"target\":\"Banner\",\"value\":\"Goal!\"}]}}}" },
            .{ .tool = "spawn", .args = "{\"name\":\"Ball\",\"components\":{\"Transform\":{\"position\":[0,3,0]},\"MeshRenderer\":{\"mesh\":\"sphere\",\"material\":\"red\"},\"RigidBody\":{},\"Collider\":{\"shape\":\"sphere\"}}}", .note = "falls through it" },
            .{ .tool = "run_lua", .args = "{\"code\":\"for i = 1, 3 do local e = zigame.world.spawn('Ring ' .. i) e:add('Transform', {position = {i * 3, 1, 0}}) e:add('Trigger', {once = true, reactions = { {on = 'enter', ['do'] = 'add_to_variable', target = 'score', value = '1'} }}) end\"}", .note = "three more" },
        },
        .verify = &.{
            .{ .tool = "play_look", .args = "{\"moments\":[{\"until\":\"score\",\"read\":\"vars.score\"}],\"end\":\"paused\"}", .note = "pictured when the score changes" },
            .{ .tool = "events", .args = "{\"kind\":\"variable_changed\"}", .note = "score 0 -> 10, with its frame" },
            .{ .tool = "eval", .args = "{\"expression\":\"vars.score\"}", .note = "10" },
            .{ .tool = "stop" },
            .{ .tool = "check", .note = "checks the rows" },
            .{ .tool = "checkpoint", .args = "{\"summary\":\"A goal that scores 10\"}" },
        },
    },
    .{
        .key = "screens",
        .budget = 6 * 1024,
        .title = "Screens: a title, a HUD, a pause menu",
        .when = "before a title, a HUD, a pause menu or any other screen",
        .intro =
        \\A screen is `ui/<name>.json`: an ordinary scene file whose root carries a `Screen`, with
        \\widgets under it laid out against the window (pixels at 1080p, or percent of the
        \\parent). The scene lists its screens in ONE `Screens` component; if `get_screens`
        \\already lists some, add your row to that entity's list (`set_component` replaces the
        \\whole `screens` list, so send every row). A `Button` emits `click` into its own
        \\reaction rows: `show_screen`, `hide_screen` (empty target: the screen the row is on),
        \\`load_scene`, `quit_game`, or any other action, which reaches the GAME's variables and
        \\entities. A script hears every press with no row at all: `zigame.on("ui_click",
        \\function(event) if event.widget == "Play" then ... end end)`; an `emit_event` row on a
        \\screen reaches no script. `set_theme` restyles every screen; `set_string` and `@key`
        \\translate them.
        \\A look used twice is a theme style: `set_theme {"theme":{"styles":{"neon":{"font":"Monoton",
        \\"glow":20,"glow_color":"accent"}}}}`, then `"style":"neon"` on a `Text`, `Button` or `Panel`
        \\(glow, outline, a panel's `image` and `image_slice`); styles `text` and `button` restyle
        \\every one that names none. A font may be one zigame bundles, named exactly (`list_fonts`:
        \\Monoton neon, Press Start 2P, Bungee, Bebas Neue, Lilita One, Orbitron, Patrick Hand, Cinzel,
        \\Creepster, Black Ops One); naming it copies it in. A screen `join` in `Screens` replaces the
        \\engine's join screen, any widget kinds: it fills `Seat1`..`Seat8`, `Seat1Name`, `Seat1Taken`,
        \\`Seat1Empty`, `Hint`, `Leave`. Back on it with nobody seated is the event `join_cancelled`: show
        \\the title again.
        \\Write a screen whole with ONE `place` call: its file as `scene`, `clear`, the `Screen` root
        \\a row whose `children` are the widgets. Never write `ui/*.json` with a script.
        \\A screen that `pauses_world` stops the game's scripts; a script that animates or runs the
        \\menu sets `runs_while_paused` on its `Script`.
        \\A play test (`tests/*.lua`, `run_tests`) has a person's hands and goes by name:
        \\`t.click("Play")`, `t.drag("Sword", "Hand")`, `t.pad_to("Play")`, and reads what is there:
        \\`t.widget("Gold").text` (`.zigame/docs/TESTING.md` -> "Screens by name").
        ,
        .category = "UI",
        .tools = &.{ "place", "get_screens", "show_screen", "hide_screen", "screen_check", "screen_layout", "set_theme", "set_string", "list_fonts" },
        .commands = &.{ "zigame screen . ls", "zigame screen . check help", "zigame theme . set pixel" },
        .example = &.{
            .{ .tool = "place", .args = "{\"scene\":\"ui/help.json\",\"clear\":true,\"entities\":[{\"name\":\"Help\",\"components\":{\"Screen\":{\"name\":\"help\",\"dim\":0.6}},\"children\":[{\"name\":\"Card\",\"components\":{\"Panel\":{\"layout\":\"column\",\"gap\":24,\"size\":[720,360],\"width_mode\":\"pixels\",\"height_mode\":\"pixels\"}},\"children\":[{\"name\":\"Heading\",\"components\":{\"Text\":{\"text\":\"How to play\",\"text_size\":56,\"weight\":\"bold\",\"size\":[100,30]}}},{\"name\":\"Close\",\"components\":{\"Button\":{\"label\":\"Close\",\"size\":[260,72],\"reactions\":[{\"on\":\"click\",\"do\":\"hide_screen\"}]}}}]}]}]}", .note = "the help screen, a Screen root over a Card" },
            .{ .tool = "get_screens", .note = "every file in ui/, and which are up" },
            .{ .tool = "spawn", .args = "{\"name\":\"Game\",\"components\":{\"Screens\":{\"screens\":[{\"name\":\"help\",\"path\":\"ui/help.json\"}]}}}" },
            .{ .tool = "show_screen", .args = "{\"name\":\"help\"}" },
        },
        .verify = &.{
            .{ .tool = "screen_check", .args = "{\"screen\":\"help\"}", .note = "no faults, in any window or language; each names its fix" },
            .{ .tool = "play_look", .args = "{\"moments\":[{\"name\":\"open\"},{\"name\":\"closed\",\"input\":\"ui_accept\",\"frames\":2}],\"end\":\"paused\"}", .note = "ui_accept presses the focused Close" },
            .{ .tool = "get_screens", .note = "help is down again" },
            .{ .tool = "stop" },
            .{ .tool = "check", .note = "screens, the theme and the strings are validated here" },
        },
    },
    .{
        .key = "prefabs",
        .title = "Prefabs: one thing, used many times",
        .when = "before anything used more than once (the player, a crate, an enemy)",
        .intro =
        \\A thing used more than once (the player, a crate, an enemy and its parts) is a prefab:
        \\`prefabs/<name>.json`, an ordinary scene file with exactly one root. A scene uses it
        \\through an INSTANCE entry that names the file and keeps only what differs:
        \\
        \\```json
        \\{ "id": 12, "name": "Player", "parent": null,
        \\  "prefab": { "source": "prefabs/player.json", "ids": {"1": 13, "2": 14},
        \\              "overrides": { "2": { "components": { "MeshRenderer": { "material": "gold" } } } } },
        \\  "components": { "Transform": { "position": [3, 0, 0] } } }
        \\```
        \\
        \\- Many at once: ONE `place` call with `prefab` rows (`position`, `rotation`, `standing`,
        \\  `components` as overrides), one checkpoint; a `group` replaces its own last run.
        \\- `ids` maps each entity of the prefab (by its id IN the prefab file) to its id in the
        \\  scene; `null` is one this instance deleted. `overrides` is keyed the same way; the
        \\  entry's own `components` are the root's overrides. A component object lists only the
        \\  changed fields; `"Comp": null` removes a component the prefab has.
        \\- `get_entity` shows EFFECTIVE values and, for an entity of an instance, a `prefab` block
        \\  with its prefab file, its id there and what it overrides.
        \\- To change EVERY instance, edit `prefabs/<name>.json` (the editor rebuilds each instance
        \\  and keeps its overrides) or call `apply_prefab` on an instance (the person is asked).
        \\- `check` refuses an instance of a prefab that does not exist, a prefab that contains
        \\  itself, and a prefab without exactly one root, naming the instance's line.
        ,
        .category = "Prefab",
        .tools = &.{ "list_prefabs", "make_prefab", "instantiate", "apply_prefab", "revert_overrides", "get_entity" },
        .example = &.{
            .{ .tool = "spawn", .args = "{\"name\":\"Crate\",\"components\":{\"Transform\":{\"position\":[0,0.5,0]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"orange\"}}}", .note = "answers its id: 2" },
            .{ .tool = "make_prefab", .args = "{\"entity\":2,\"path\":\"prefabs/crate.json\"}", .note = "the Crate is now its first instance" },
            .{ .tool = "instantiate", .args = "{\"path\":\"prefabs/crate.json\",\"position\":[2,0,0],\"standing\":true}", .note = "answers the new root: 3" },
            .{ .tool = "set_component", .args = "{\"entity\":3,\"component\":\"MeshRenderer\",\"fields\":{\"material\":\"gold\"}}", .note = "an override on that one only" },
        },
        .verify = &.{
            .{ .tool = "get_entity", .args = "{\"entity\":3}", .note = "its prefab block lists the MeshRenderer.material override" },
            .{ .tool = "list_prefabs", .note = "prefabs/crate.json, used by 2 in the open scene" },
            .{ .tool = "check" },
            .{ .tool = "checkpoint", .args = "{\"summary\":\"Crates from one prefab\"}", .note = "writes the scene with both instances collapsed" },
        },
    },
    .{
        .key = "animation",
        .title = "Animation: clips, trees, layers, state machines, limbs",
        .when = "before a clip, gait blends, arms acting as legs walk, idle-walk-run-jump, or a grab",
        .budget = 8 * 1024,
        .intro =
        \\`Animator` plays one clip of the model, or a `BlendTree` by its `name` (idle, walk and run
        \\by speed). What plays OVER it is `AnimationLayers` on the same entity, up to 8 rows, the
        \\first lowest: legs climb while the arms swing a sword, a breath on top of everything.
        \\
        \\- `clip`: a clip or a tree's name; empty plays nothing. A change fades over `fade` s.
        \\- `bones`: which bones, each with everything under it; `-` leaves one out with everything
        \\  under it. `Spine, -Head` is the upper body without the head. Empty is the whole body.
        \\- `mode`: `override` takes the place of the pose below; `additive` adds how far the clip
        \\  has moved from its first frame (a recoil, a breath, a lean).
        \\- `weight`: 0 is no layer, 1 all of it. `speed`, `loop` and `time` are its own clock.
        \\- A second tree: put its `BlendTree` on a child with no `Animator`; name it in `clip`.
        \\- Root motion stays the `Animator`'s, unless the layer sets `root_motion`.
        \\
        \\**A state machine** chooses the clips: `AnimationStates.machine` names a `.states.json`
        \\under `assets/` that every character of the kind shares (the file below). A state plays a
        \\clip or a tree on a `layer` ("" is the `Animator`, else a layer row's name); a layer starts
        \\in its first state. A transition goes `from` a state (`*`: any) `to` one when all of
        \\`when` holds, and cross-fades over `fade` s: `speed > 3`, `grounded`, `!grounded`, a
        \\trigger's name (spent when taken), `finished` (a clip that does not loop ended), `time >=
        \\2` (seconds in the state), `progress > 0.5`. An event at a `time` in a state reaches
        \\scripts as `animation_event`. A character keeps only its parameters and where each layer
        \\is, so saves, rollback and replays resume mid-fade.
        \\
        \\Read the real names first, never guess them: `eval` `animation.clips(Hero)` and
        \\`animation.bones(Hero)`. `check` names an unknown clip, bone, state, parameter or layer
        \\with the nearest real one. A script without a machine plays a layer itself:
        \\`zigame.animation.set_layer(self, "Arms", { clip = "Slash", time = 0 })`.
        \\
        \\`LimbIk` bends up to 8 limbs AFTER the clips and layers: an end `bone` (a hand, a foot)
        \\reaches a `target` (`mode` reach) or `find`s a surface by ray, palm or sole to it (`pad`),
        \\`fingers` closing on it. It plants, holds while the body moves, then steps;
        \\what no limb reaches moves the hips (`body_reach`). `look_bones` ("Neck 30, Head 50")
        \\turn to `look_target`. From a script: `zigame.animation.reach(self, "Hand", {x = 0.5,
        \\y = 1.5, z = 0.6})`, `find`, `plant`, `release`, `look_at`; `limb_stats` measures each limb.
        ,
        .category = "Animation",
        .tools = &.{ "set_component", "eval", "animation_states", "animation_graph", "check", "limb_stats" },
        .commands = &.{"zigame animation . states 2 --frames 120"},
        .files = &.{
            .{
                .path = "assets/animations/hero.states.json",
                .text =
                \\{
                \\  "parameters": [
                \\    { "name": "speed" },
                \\    { "name": "grounded", "kind": "bool", "value": 1 },
                \\    { "name": "jump", "kind": "trigger" },
                \\    { "name": "attack", "kind": "trigger" }
                \\  ],
                \\  "states": [
                \\    { "name": "Idle", "clip": "Stand" },
                \\    { "name": "Walk", "clip": "Walk" },
                \\    { "name": "Run", "clip": "Walk", "speed": 2 },
                \\    { "name": "Jump", "clip": "Lunge", "loop": false },
                \\    { "name": "Rest", "layer": "Arms", "clip": "" },
                \\    { "name": "Attack", "layer": "Arms", "clip": "Slash", "loop": false }
                \\  ],
                \\  "transitions": [
                \\    { "from": "Idle", "to": "Walk", "when": "speed > 0.1" },
                \\    { "from": "Walk", "to": "Idle", "when": "speed <= 0.1" },
                \\    { "from": "Walk", "to": "Run", "when": "speed > 3" },
                \\    { "from": "Run", "to": "Walk", "when": "speed <= 3" },
                \\    { "from": "*", "to": "Jump", "when": "jump, grounded", "fade": 0.1 },
                \\    { "from": "Jump", "to": "Idle", "when": "finished" },
                \\    { "from": "Rest", "to": "Attack", "when": "attack", "fade": 0.05 },
                \\    { "from": "Attack", "to": "Rest", "when": "finished" }
                \\  ],
                \\  "events": [{ "state": "Attack", "time": 0.25, "name": "hit" }]
                \\}
                \\
                ,
            },
            .{
                .path = "scripts/hero.lua",
                .text =
                \\local speed = 0
                \\
                \\function on_start(self)
                \\  zigame.on("animation_event", function(ev)
                \\    if ev.entity.id == self.id and ev.name == "hit" then zigame.log("hit!") end
                \\  end)
                \\end
                \\
                \\function on_update(self, dt)
                \\  local target = zigame.input.down("up") and 5 or 0
                \\  speed = speed + math.max(-8 * dt, math.min(4 * dt, target - speed))
                \\  zigame.animation.set_param(self, "speed", speed)
                \\  if zigame.input.pressed("jump") then zigame.animation.fire(self, "jump") end
                \\  if zigame.input.pressed("fire") then zigame.animation.fire(self, "attack") end
                \\end
                \\
                ,
            },
        },
        .example = &.{
            .{ .tool = "spawn", .args = "{\"name\":\"Hero\",\"components\":{\"Transform\":{\"position\":[0,0,0]},\"MeshRenderer\":{\"mesh\":\"assets/models/hero.glb\"},\"Animator\":{\"clip\":\"Stand\"},\"Script\":{\"path\":\"scripts/hero.lua\"}}}", .note = "a model with clips; answers its id: 2" },
            .{ .tool = "eval", .args = "{\"expression\":\"animation.clips(Hero)\"}", .note = "the names a state's clip takes" },
            .{ .tool = "set_component", .args = "{\"entity\":2,\"component\":\"AnimationLayers\",\"fields\":{\"layers\":[{\"name\":\"Arms\",\"clip\":\"\",\"bones\":\"Spine, -Head\",\"loop\":false},{\"name\":\"Breath\",\"clip\":\"Breathe\",\"mode\":\"additive\",\"weight\":0.5}]}}", .note = "the machine plays Arms; Breath plays over both" },
            .{ .tool = "set_component", .args = "{\"entity\":2,\"component\":\"AnimationStates\",\"fields\":{\"machine\":\"assets/animations/hero.states.json\"}}" },
            .{ .tool = "set_component", .args = "{\"entity\":2,\"component\":\"LimbIk\",\"fields\":{\"limbs\":[{\"name\":\"Hand\",\"bone\":\"Hand\"}],\"look_bones\":\"Head 50\",\"look_target\":[0,1.6,3],\"look_weight\":1}}", .note = "a hand a script reaches with; the head looks ahead" },
        },
        .verify = &.{
            .{ .tool = "check", .note = "every clip, bone, state, parameter, layer and limb named" },
            .{ .tool = "play_look", .args = "{\"moments\":[{\"name\":\"run\",\"input\":\"up:hold\",\"frames\":90},{\"name\":\"mid-jump\",\"input\":[\"jump\",\"fire\"],\"frames\":20}],\"end\":\"paused\"}", .note = "running, then mid-jump, the arms swinging" },
            .{ .tool = "animation_states", .args = "{\"entity\":2}", .note = "Jump and Arms Attack now; Idle > Walk > Run > Jump taken" },
            .{ .tool = "animation_graph", .args = "{\"entity\":2}", .note = "the machine as boxes and arrows, Jump and Attack lit: look at it", .runs = false },
            .{ .tool = "events", .args = "{\"kind\":\"script_event\"}", .note = "\"hit\", a quarter second into the swing" },
            .{ .tool = "limb_stats", .note = "Hand: free (nothing reached yet)" },
            .{ .tool = "stop" },
            .{ .tool = "checkpoint", .args = "{\"summary\":\"The hero walks, runs, jumps and swings\"}" },
        },
    },
    .{
        .key = "characters",
        .title = "Characters: falls, hits, get-ups, poses, another model's clips",
        .when = "before characters are hit, fall, get up or play another model's clips",
        .budget = 7 * 1024,
        .intro =
        \\`Ragdoll` on the entity whose `MeshRenderer` draws a skinned model lets it fall. Its clips
        \\play until it is told to; then it goes limp from the pose it is in, every bone as fast as
        \\it was, comes to rest and gets up where it lies. It needs nothing else: a body of capsules
        \\and boxes is fitted to the skeleton as the model loads, for people, animals, tails, wings.
        \\
        \\- `get_up_after`: seconds it lies still before it rises by itself; 0 waits for
        \\  `zigame.ragdoll.get_up(entity)`.
        \\- `from_back`, `from_front`, `from_left`, `from_right`: its get-up clips, chosen by the side
        \\  it lies on. Without one it rises into whatever its `Animator` plays.
        \\- `knock_down`: the push that fells it, as the speed it gives the whole body, m/s. A lighter
        \\  one rocks the limb it met, over the clip (`rock`, `recover`).
        \\- `loose`: bones that hang while the clips play: `LeftUpperArm`, or `Tail 0.5`.
        \\- `ActiveRagdoll` beside it: it stands by its own strength, and what touches it moves it.
        \\  For the one or two in front of the camera.
        \\
        \\**A shot** meets the bones, not the capsule: the hit of a `raycast` has `bone`, `region`
        \\("left arm") and `part`. Hand them on: `zigame.ragdoll.push(hit.entity, push, hit.part,
        \\hit.point)`, in kg m/s. 8 is a heavy bullet and rocks an arm, 110 throws a person of 55 kg;
        \\`zigame.ragdoll.fall` takes the same and always fells. Never move the body yourself: the
        \\capsule follows it. Events: `ragdoll_hit`, `ragdoll_fell`, `ragdoll_settled`, `ragdoll_up`.
        \\
        \\**A pose by hand**: `pose_bones` turns bones over the clips, or adds to them, in degrees, and
        \\`save_as` keeps the pose to play like a clip. In a script `zigame.animation.turn_bone(self,
        \\"Head", { x = 0, y = 30, z = 0 }, { ease = 0.2 })`, `zigame.animation.release_bone`.
        \\
        \\**A face**: `blend_shapes` lists the shapes (morph targets) a model has and wears them by name.
        \\In a script `zigame.animation.set_shapes(self, { Smile = 0.4, JawOpen = 0.1 })`, a hundred a
        \\tick if you like. What follows the camera goes through `zigame.animation.set_view_shapes`: drawn,
        \\no part of the game, so a match stays one.
        \\
        \\**Another model's clips**: `borrow_clips` has this model play them, whatever its size and its
        \\bones' names; they then play by name like its own. Look at each, and at a pose you kept:
        \\`render_asset` with `clip` draws it picture by picture.
        \\
        \\**Over the network** the model's entity gets `Replicated` with `fields` "Animator, Ragdoll"
        \\and `velocity` false. Push and fell in the host's scripts only.
        ,
        .category = "Animation",
        .tools = &.{ "make_body", "get_body", "ragdoll_stats", "pose_bones", "blend_shapes", "borrow_clips", "render_asset", "check" },
        .files = &.{
            .{
                .path = "scripts/target.lua",
                .text =
                \\-- Shot in the chest when fire is pressed: it falls, lies a second and gets up.
                \\function on_start(self)
                \\  zigame.on("ragdoll_fell", function(event)
                \\    if event.source == self then zigame.log("down") end
                \\  end)
                \\  zigame.on("ragdoll_up", function(event)
                \\    if event.source == self then zigame.log("up again") end
                \\  end)
                \\end
                \\
                \\function on_update(self, dt)
                \\  if not zigame.input.pressed("fire") then return end
                \\  local at = self:world_position()
                \\  local from = { x = at.x, y = at.y + 1.2, z = at.z + 6 }
                \\  local aim = { x = 0, y = 0, z = -1 }
                \\  local hit = zigame.physics.raycast(from, aim, 20)
                \\  if hit and hit.ragdoll then
                \\    zigame.log("hit in the " .. hit.region)
                \\    zigame.ragdoll.push(hit.entity, { x = 0, y = 20, z = -200 }, hit.part, hit.point)
                \\  end
                \\end
                \\
                ,
            },
        },
        .example = &.{
            .{ .tool = "spawn", .args = "{\"name\":\"Ground\",\"components\":{\"Transform\":{\"position\":[0,0,0]},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"ground\"},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"plane\"}}}" },
            .{ .tool = "make_body", .args = "{\"model\":\"assets/models/hero.glb\"}", .note = "only to correct it by hand; without the file the same one is fitted" },
            .{ .tool = "spawn", .args = "{\"name\":\"Hero\",\"components\":{\"Transform\":{\"position\":[0,0,0]},\"MeshRenderer\":{\"mesh\":\"assets/models/hero.glb\"},\"Animator\":{\"clip\":\"Idle\"},\"Ragdoll\":{\"get_up_after\":1},\"Script\":{\"path\":\"scripts/target.lua\"}}}", .note = "a player's model goes under the entity with its CharacterBody" },
        },
        .verify = &.{
            .{ .tool = "check", .note = "a clip, a bone or a body file it names that is not there" },
            .{ .tool = "play_look", .args = "{\"moments\":[{\"name\":\"stands\",\"frames\":10},{\"name\":\"lies\",\"input\":\"fire\",\"until\":\"ragdoll_settled\"},{\"name\":\"up again\",\"until\":\"ragdoll_up\"}],\"end\":\"paused\"}", .note = "shot, lying still, up again where it lay: a picture of each" },
            .{ .tool = "logs", .note = "hit in the chest, down, up again" },
            .{ .tool = "ragdoll_stats", .note = "`animated` again; while it lies: `limp`, where its pelvis is, and whether it lacks the room to get up" },
            .{ .tool = "screenshot", .args = "{\"debug\":\"bodies\"}", .note = "its body over it", .runs = false },
            .{ .tool = "stop" },
            .{ .tool = "checkpoint", .args = "{\"summary\":\"The hero can be shot down and gets up\"}" },
        },
    },
    .{
        .key = "procgen",
        .title = "Planets: a world from a seed",
        .when = "before a world grown from a seed (a planet or a terrain volume)",
        .intro =
        \\A `Planet` (round) or `TerrainVolume` (a box) is a component — `radius`/`size`, `seed`,
        \\`max_height`, `graph`: a `.gen.json` under `assets/` of noise, curve, blend, `caves` and
        \\`biome` nodes plus scatter rules for foliage and rocks (empty is the default;
        \\`.zigame/docs/PROCGEN.md` lists them; "icy poles" is a biome rule there, never a mesh);
        \\`structures` names a `.wfc.json` tile set whose ruins the seed places. A world you spawn
        \\is drawn `seamless`, with no band where its levels of detail meet; in a scene file you
        \\write by hand, say `"seamless": true`. A
        \\`FloatingOrigin` keeps a big world near zero; an `Environment` whose sky is
        \\atmosphere gives it air and a day. Seed + graph + edit log IS the world: compare its
        \\world_digest.
        ,
        .tools = &.{ "planet_stats", "edit_planet", "regenerate_region" },
        .commands = &.{"zigame planet . stats"},
        .example = &.{
            .{ .tool = "spawn", .args = "{\"name\":\"World\",\"components\":{\"Transform\":{\"position\":[0,-60,0]},\"Planet\":{\"radius\":40,\"max_height\":4,\"resolution\":8,\"detail\":3}}}", .note = "a game world: radius 200+, detail 5" },
            .{ .tool = "edit_planet", .args = "{\"entity\":2,\"op\":\"dig\",\"center\":[0,-18,0],\"radius\":3}", .note = "a crater at the pole; the log is saved" },
            .{ .tool = "regenerate_region", .args = "{\"entity\":2,\"now\":true}" },
        },
        .verify = &.{
            .{ .tool = "planet_stats", .args = "{\"entity\":2}", .note = "chunks, triangles, edits, the digest" },
            .{ .tool = "screenshot", .args = "{\"debug\":\"chunks\"}", .runs = false },
            .{ .tool = "check", .note = "a bad graph is named by file and node" },
        },
    },
    .{
        .key = "landscape",
        .title = "Landscape: large ground from a height map",
        .when = "before ground larger than a few hundred metres, or shaped by a height map",
        .intro =
        \\A `Terrain` with a `heightmap` is ground from a file: up to 8193 x 8193 samples, 8 x 8 km at
        \\a metre, drawn in tiles that grow coarser far off and solid everywhere (no `Collider` to
        \\add). The file, under `assets/`: a 16-bit grey PNG, a raw
        \\`.r16` (little-endian, rows from -Z to +Z), or tiles as `land/tile_{x}_{y}.r16`. Never 8
        \\bits: it stands in steps. `size` is the side in metres: samples a side less one is a metre a
        \\sample. `height` is black to white, up from the entity's own height.
        \\
        \\**No file yet?** Write one with a short script of your own, 1025 or 2049 a side: numbers
        \\-> 0..65535 -> two bytes each. Give it large shapes first (a valley to play in, one
        \\landmark), then finer ones. Place things by asking for the ground: `zigame.terrain.height(x, z)`
        \\and `zigame.terrain.normal(x, z)` answer anywhere on the map, drawn or not.
        \\
        \\**Ground and growth.** `TerrainMaterials` paints up to 8 materials over the map, each where
        \\its slope, its height and a `mask` picture say, each row over the ones before. `TerrainScatter`
        \\grows primitives by rule (density, spacing, slope, height, a mask, `on_material`, a seed): the
        \\same places everywhere, drawn out to `draw_distance`. A body goes through them until the rule's
        \\`solid` says what stops it: `whole` for rocks, `trunk` for trees.
        \\
        \\**A cave, a tunnel, a hole.** A map has one height a place. A `TerrainVolume` with
        \\`"cuts_terrain": true` over it is the land there: the map's own ground, until `edit_planet`
        \\digs inside its box (`size`, around its entity). Put it in the scene, over one terrain.
        ,
        .tools = &.{ "eval", "edit_planet" },
        .example = &.{
            .{ .tool = "spawn", .args = "{\"name\":\"Land\",\"components\":{\"Transform\":{\"position\":[0,0,0]},\"Terrain\":{\"heightmap\":\"land.r16\",\"size\":1024,\"height\":160,\"material\":\"#5d7a45\"},\"TerrainMaterials\":{\"materials\":[{\"material\":\"#77736b\",\"slope_min\":30},{\"material\":\"#f2f2f2\",\"height_min\":120,\"height_blend\":12}]},\"TerrainScatter\":{\"rules\":[{\"mesh\":\"cone\",\"material\":\"#2e5a2a\",\"density\":0.004,\"spacing\":4,\"on_material\":0,\"scale\":[2,6,2]}]}}}", .note = "assets/land.r16, 1025 x 1025 samples; rock on the steep, snow up high, trees on the rest" },
            .{ .tool = "eval", .args = "{\"expression\":\"terrain.height(120, -80)\"}", .note = "where to stand something" },
            .{ .tool = "spawn", .args = "{\"name\":\"Ball\",\"components\":{\"Transform\":{\"position\":[120,165,-80]},\"MeshRenderer\":{\"mesh\":\"sphere\"},\"Collider\":{\"shape\":\"sphere\",\"size\":[0.5,0.5,0.5]},\"RigidBody\":{\"motion\":\"dynamic\"}}}" },
        },
        .verify = &.{
            .{ .tool = "check", .note = "a map that is missing, not grey, not square or too large is named; so are a mask that is not there and growth on a material slot the terrain has not" },
            .{ .tool = "play_look", .args = "{\"moments\":[{\"frames\":480}],\"end\":\"paused\"}", .note = "from near the ground" },
            .{ .tool = "eval", .args = "{\"expression\":\"Ball.Transform.position.y - terrain.height(Ball.Transform.position.x, Ball.Transform.position.z)\"}", .note = "above 0: it stands on the ground" },
            .{ .tool = "screenshot", .args = "{\"camera\":\"editor\"}", .note = "and from far and above", .runs = false },
            .{ .tool = "stop" },
        },
        .outro =
        \\A camera that sees the far hills needs `Camera.far` past them, and fog in the `Environment`
        \\gives them their distance.
        ,
    },
    .{
        .key = "weather",
        .title = "Weather: rain, snow, storms, wind, clouds, and lamps at night",
        .when = "before rain, snow, storms, wind or lamps that come on at dusk",
        .intro =
        \\One `Weather` a scene is state of the game: a `kind` (clear, cloudy, overcast, rain, storm,
        \\snow, fog, sandstorm) with its wind. `set_environment` with `weather` makes it, or changes
        \\it: while the game plays, all of it moves to the new kind over `blend_seconds`.
        \\`changes_minutes` lets it change by itself, the same way for one `seed`; `climate` says
        \\whether that brings rain, snow or sand. A saved game keeps it when its entity has `Persist`.
        \\
        \\**Rules of the game.** A script writes `kind`, and reads `wetness` (0 dry to 1, up in rain,
        \\slowly down after) and `snow_depth` (metres): a wet road is slippery, deep snow is slow.
        \\The entity is `zigame.world.find("Weather")`: its `:set("Weather", …)` changes `kind`, its
        \\`:get("Weather")` has the rest.
        \\
        \\**It all comes with the kind**; make no particles or sounds for it. Clouds close and shade the
        \\ground, drops and flakes fall, the ground gets wet, puddles stand and snow lies, a storm has
        \\lightning with thunder after it, and rain and wind are heard. None of it is under a roof,
        \\which is any mesh that casts a shadow. A `Clouds` component is the sky of a fair day.
        \\
        \\**The wind** blows on every `Cloth`, on particles that have `drag`, on the smoke, sparks and
        \\flames of an `Effect` (as much as the `drift` in its file says), and leans what a
        \\`TerrainScatter` grows when it is taller than wide. `weather_wind` on each is its share: 0
        \\for a flag indoors. `wind` on the `Weather` sets its speed, else the kind does.
        \\`sound` off silences all of it, for a game with recordings of its own.
        \\
        \\**Lamps at dusk.** Beside a lamp's `Light` or its glowing mesh put a `NightLight`: off by
        \\day, up as the sun sinks, one lamp after another, and on under a storm. Nothing to script.
        \\Under an `atmosphere` sky the events `dawn` and `dusk` say when the sun rises and sets:
        \\`zigame.on("dusk", …)`, or a reaction on the entity with the `Environment`.
        ,
        .tools = &.{ "set_environment", "get_environment" },
        .example = &.{
            .{ .tool = "set_environment", .args = "{\"environment\":{\"sky\":\"atmosphere\",\"time_of_day\":17.7,\"day_length\":600},\"weather\":{\"kind\":\"rain\",\"blend_seconds\":10}}", .note = "a day of ten minutes, near dusk, in the rain" },
            .{ .tool = "spawn", .args = "{\"name\":\"Lamp\",\"components\":{\"Transform\":{\"position\":[2,3,0],\"scale\":[0.3,0.3,0.3]},\"MeshRenderer\":{\"mesh\":\"sphere\"},\"Material\":{\"emissive\":[1,0.75,0.4,1],\"emissive_strength\":4},\"Light\":{\"kind\":\"point\",\"color\":[1,0.75,0.4,1],\"intensity\":20,\"range\":12},\"NightLight\":{}}}", .note = "make it a prefab for a street of them" },
        },
        .verify = &.{
            .{ .tool = "check", .note = "two of a kind, and a NightLight with nothing to dim, are named" },
            .{ .tool = "play_look", .args = "{\"moments\":[{\"frames\":60},{\"frames\":600}],\"end\":\"paused\"}", .note = "the lamp off, then on" },
            .{ .tool = "get_environment", .note = "its `weather` says how wet the ground is now" },
            .{ .tool = "stop" },
        },
    },
    .{
        .key = "crowds",
        .title = "Crowds",
        .when = "before hundreds of units marching on a target",
        .intro =
        \\A `Crowd` is up to a million units outside the ECS, walking to every entity tagged
        \\`target_tag` (the cells under its collider: an area) around static colliders. Units are live
        \\state (no checkpoint): `crowd_spawn`, `crowd_query`, `crowd_damage`; scripts use
        \\`zigame.crowd.*` (`nearest` aims a turret). A `CrowdWaves` spawn point sends growing waves;
        \\`attack_damage` hurts every `Health` tagged `attack_tags` the units reach (a `hit`).
        ,
        .tools = &.{"crowd_stats"},
        .example = &.{
            .{ .tool = "spawn", .args = "{\"name\":\"Base\",\"components\":{\"Transform\":{\"position\":[20,0,0]},\"Tag\":{\"value\":\"base\"}}}" },
            .{ .tool = "spawn", .args = "{\"name\":\"Swarm\",\"components\":{\"Crowd\":{\"spawn_at_start\":500,\"target_tag\":\"base\",\"attack_damage\":0.5}}}", .note = "id 3" },
            .{ .tool = "spawn", .args = "{\"name\":\"Gate\",\"components\":{\"Transform\":{\"position\":[-20,0,0]},\"CrowdWaves\":{\"crowd\":3,\"count\":200,\"next_in\":0.5}}}" },
            .{ .tool = "step", .args = "{\"frames\":60}" },
            .{ .tool = "crowd_damage", .args = "{\"entity\":3,\"position\":[0,0,0],\"radius\":2}" },
        },
        .verify = &.{
            .{ .tool = "crowd_stats" },
            .{ .tool = "events", .args = "{\"kind\":\"crowd_death\"}" },
        },
    },
    .{
        .key = "navigation",
        .title = "Characters that find their own way",
        .when = "before a guard, enemy, pet, crowd or anybody who walks somewhere",
        .intro =
        \\A `NavAgent` walks its entity to a place, to somebody or from point to point: round walls, up stairs,
        \\through doors, round the other agents. With a `CharacterBody` it moves that body; without one it moves
        \\the `Transform`, which costs less. Nothing is baked: the ground is what is solid (`Collider` with a
        \\static `RigidBody`, `Terrain`, dug ground, a `Tilemap`), and a door, a crate or a new tunnel is taken
        \\in by itself. `points` is a patrol, `target` an entity to follow; `stop_distance` is the room it keeps.
        \\To leave the ground it needs the number for it: `jump_far`, `jump_up`, `drop` (metres; 0 is never).
        \\`NavArea` prices ground (mud, road, `blocked`), `NavLink` places a ladder, a lift or a jump.
        ,
        .tools = &.{ "nav_report", "nav_route" },
        .example = &.{
            .{ .tool = "spawn", .args = "{\"name\":\"Ground\",\"components\":{\"Transform\":{\"position\":[0,-0.5,0],\"scale\":[24,1,14]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"Collider\":{\"scaled\":true},\"RigidBody\":{\"motion\":\"static\"}}}" },
            .{ .tool = "spawn", .args = "{\"name\":\"Wall\",\"components\":{\"Transform\":{\"position\":[0,1.5,-2],\"scale\":[0.3,3,10]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"Collider\":{\"scaled\":true},\"RigidBody\":{\"motion\":\"static\"}}}" },
            .{ .tool = "spawn", .args = "{\"name\":\"Guard\",\"components\":{\"Transform\":{\"position\":[-8,0.95,-4]},\"CharacterBody\":{},\"NavAgent\":{\"points\":[{\"position\":[8,0,-4]},{\"position\":[-8,0,-4]}],\"wait\":1,\"reactions\":[{\"on\":\"custom\",\"event\":\"stuck\",\"do\":\"emit_event\",\"target\":\"guard_lost\"}]}}}", .note = "id 4" },
            .{ .tool = "spawn", .args = "{\"name\":\"Dog\",\"components\":{\"Transform\":{\"position\":[-9,0.3,0],\"scale\":[0.4,0.6,0.4]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"NavAgent\":{\"target\":4,\"stop_distance\":2,\"speed\":4,\"radius\":0.3,\"height\":0.6}}}" },
            .{ .tool = "nav_report", .note = "before Play: `2 agent(s): 2 ready`, or who is `cut off` and what would help (`a jump_far of 2.5`)" },
        },
        .verify = &.{
            .{ .tool = "step", .args = "{\"frames\":900}" },
            .{ .tool = "nav_report", .note = "while it plays: who is stuck, where and why" },
            .{ .tool = "events", .args = "{\"kind\":\"script_event\"}", .note = "`arrived` with the number of the point" },
            .{ .tool = "stop" },
        },
        .outro =
        \\From Lua: `zigame.nav.go_to(guard, player)`, `.stop`, `.state`, `.can_reach`, `.distance`, `.random`,
        \\`.best_spot` (cover from somebody, sight of somebody, at a range). `arrived`, `stuck` and `link` are events
        \\for `zigame.on` and for `reactions`, where `stuck` and `link` are the `event` of a `custom` row; play the
        \\jump on `link`. Send nobody to stand right before a door: there the others wait for their turn. To see the
        \\ground and the ways: `set_debug_draw` `{"show":["nav_mesh"]}`.
        \\`zigame.nav.find_path` is the small flat grid a script describes itself, not this.
        ,
    },
    .{
        // D30: a hot loop leaves Lua for Zig (round fixes10, the brief: "when the
        // perf monitor or overlay names a script over budget that moves many
        // entities, move that system to Zig").
        .key = "native",
        .title = "Native code: a hot loop in Zig",
        .when = "when get_perf or the overlay names a script over budget that moves many entities",
        .intro =
        \\A script that moves hundreds of entities every step is the first thing over budget: every
        \\field it reads or writes crosses into Lua. `get_perf` says first what costs the most, on whom
        \\and what to do next. When that is such a script, move its loop to Zig. `src/root.zig`
        \\declares components and systems with the SDK (`@import("zigame")`); `build_native`
        \\compiles it with the pinned Zig and loads it (it asks the person, and only a project they
        \\trust builds). Its components join the registry like built-ins; its systems run every
        \\fixed step while playing. Keep Lua for one-off logic. `zigame build` carries it to the
        \\desktop and `zigame build --web` links it into the browser module, with the same digests.
        ,
        .tools = &.{ "get_perf", "build_native" },
        .commands = &.{ "zigame native . --json", "zigame build . --web" },
        .files = &.{.{ .path = "src/root.zig", .text = native_example }},
        .example = &.{
            .{ .tool = "get_perf", .note = "its first lines name the script, its entity and its line: the loop to move" },
            .{ .tool = "build_native", .note = "asks the person; Drift's fields, the system, any src/root.zig:<line> error" },
            .{ .tool = "spawn", .args = "{\"name\":\"Mote\",\"components\":{\"Transform\":{\"position\":[0,0,0]},\"Drift\":{\"velocity\":[0,0,2]}}}", .note = "id 2" },
            .{ .tool = "step", .args = "{\"frames\":60}" },
        },
        .verify = &.{
            .{ .tool = "get_entity", .args = "{\"entity\":2}", .note = "a second at 2 m/s: z is 2" },
            .{ .tool = "get_perf", .note = "the system's time, against the script's before" },
            .{ .tool = "check", .note = "a system that failed or panicked is named here" },
        },
        .outro =
        \\Take the loop out of the script (or its `Script` off those entities) so nothing moves
        \\twice. A panic stops the module until the next `build_native`; in a browser it stops the
        \\game, so run it on the desktop first.
        ,
    },
    .{
        .key = "publish",
        .title = "Publish: a release people can download",
        .when = "before a release people can download",
        .intro =
        \\`publish` builds a release on this machine (it asks the person first): the version
        \\bumped in `project.json`, the changelog of checkpoint captions prepended to
        \\`CHANGELOG.md`, ONE `edit: Release <version>` checkpoint, every target built into
        \\`dist/releases/<version>/`, and the tag `v<version>`. Nothing leaves the machine: the
        \\upload to itch.io is the person's (`zigame publish <dir> upload`, the `/publish`
        \\sheet). `plan_publish` answers what a publish would do and everything that would
        \\refuse it, without doing anything.
        ,
        .extra = .publish_targets,
        .tools = &.{ "get_publish_settings", "set_publish_settings", "plan_publish", "publish", "get_signing", "write_publish_workflow" },
        .commands = &.{ "zigame publish . ls", "zigame publish . plan", "zigame publish . --bump patch", "zigame publish . upload" },
        .example = &.{
            .{ .tool = "get_publish_settings" },
            .{ .tool = "set_publish_settings", .args = "{\"settings\":{\"targets\":[\"windows\",\"web\"],\"itch\":\"someone/my-game\"}}" },
            .{ .tool = "check", .note = "a project check refuses is not published" },
            .{ .tool = "plan_publish", .args = "{\"bump\":\"patch\"}", .note = "the version, the changelog, each target, the problems" },
            .{ .tool = "publish", .args = "{\"bump\":\"patch\"}", .note = "asks the person; builds everything", .runs = false },
        },
        .verify = &.{
            .{ .tool = "get_publish_settings", .note = "the targets and the page, as saved" },
            .{ .tool = "history", .args = "{\"limit\":1}", .note = "after a publish: the edit: Release checkpoint" },
        },
        .outro =
        \\`publish` answers every artefact with its path, size, sha256 and signing; say them back
        \\to the person, and say that uploading is theirs.
        \\
        \\No certificate, or no itch.io page? Offer each once, with what it brings and costs (a
        \\certificate, paid by the year, puts their name on a download: the warning ends on a Mac at
        \\once, on Windows only with time, and a PC with Smart App Control on refuses a game without
        \\one; itch.io is free), and build without it.
        \\
        \\Signing: the person reads you their thumbprint (`certutil -user -store My`, or
        \\`dir Cert:\CurrentUser\My` in PowerShell); `set_signing` it, then `test_signing`
        \\(each asks). Never ask for a password.
        ,
    },
    .{
        .key = "upgrade",
        .title = "Upgrade: a newer zigame, tried on a copy",
        .when = "before moving to a newer zigame",
        .intro =
        \\`upgrade_project` tries the project on this zigame on a copy (it asks the person). The
        \\project's own engine and this one each play the copy: a picture of each scene, each
        \\screen's layout, the play tests, the replays, a short bench. `upgrade_report` lists every
        \\difference, the worst first, and `copy`, the folder of the copy. Nothing in the project
        \\changes until `take`, ONE `upgrade: <old> → <new>` checkpoint that Undo reverts. An old
        \\engine not on this computer is not fetched: the report is one-sided and says how to get it.
        ,
        .tools = &.{ "upgrade_project", "upgrade_report" },
        .commands = &.{ "zigame upgrade . --try", "zigame upgrade . report --json", "zigame upgrade . again", "zigame upgrade . take" },
        .example = &.{
            .{ .tool = "upgrade_project", .note = "asks the person; copies the project, plays it on both engines", .runs = false },
            .{ .tool = "upgrade_report", .note = "how far it is; then the differences, the worst first" },
            .{ .tool = "upgrade_project", .args = "{\"action\":\"again\"}", .note = "after a fix written in `copy`, never in the project", .runs = false },
        },
        .verify = &.{
            .{ .tool = "upgrade_report", .args = "{\"detail\":true}", .note = "every difference: broken and diverged come first" },
        },
        .outro =
        \\Fix what the report names in the copy, then `again`: only the new side plays again.
        \\Say the differences back to the person, with what could not be compared (`missed`), and
        \\let them choose: `take` (refused when a file it writes was changed in the project since),
        \\or `leave`, which deletes the copy.
        ,
    },
    .{
        .key = "art",
        .title = "Art: a hero and props made in Blender, to a bar",
        .when = "before a model made in Blender (the Look and Dress passes)",
        // Ten doors, each with its line and command (blender_stage and
        // blender_stages came in run 6): 5.4 KB.
        .budget = 6 * 1024,
        .intro =
        \\Never primitives: a stage sculpts ONE smooth piece, paints it in large cel-friendly
        \\colour regions, and rigs and animates what moves. Sources are art/<name>.blend;
        \\every save writes assets/models/<name>.glb, unless art/<name>.blend.export.json says
        \\{"export": false} (only rendered). `blender_stage` runs a shipped stage, no approval:
        \\creature (fox, cat, kit, a biped; face, ears, tail, idle/run/jump), rock, island, tree,
        \\bush, crystal, lantern, lods. Ask `blender_stages` what one takes before you guess: a
        \\key it does not take is refused. **Every model in ONE message**: each call answers at once
        \\and they are made side by side. `spawn` says where it stands (a list of rows for copies):
        \\it is in the scene from then on, a plain box until it is made, so the person sees the
        \\scene fill. A later answer says what each came to: triangles, size, clips.
        \\Your own Python is `blender_run`: it asks, and is kept as art/scripts/. JUDGE each: the
        \\three checks green (a prop passes rig and animation as static), then LOOK at `blender_render`
        \\three_quarter and front and at the exported file (`render_asset`; `left` is the model's
        \\own left): a silhouette that reads, no facets or ripples, the face reads, clean colour
        \\borders. Short of that, change the params and build again. If `blender_status` finds no
        \\Blender, offer it once (it is free; only the person can set it up: /blender), and go on
        \\with a CC0 kit.
        \\
        \\Blender 5.2 traps: scripts run as `__zigame_job__` (no `__main__` block runs); image
        \\pixels start at the bottom row; load images by absolute path before saving; no Solidify
        \\outline (the engine draws its own).
        ,
        .tools = &.{ "blender_status", "blender_stages", "blender_stage", "blender_run", "art_check_mesh", "art_check_rig", "art_check_animation", "blender_render", "blender_export", "render_asset" },
        .example = &.{
            .{ .tool = "blender_status", .note = "found? its version" },
            .{ .tool = "blender_stages", .args = "{\"stage\":\"creature\"}", .note = "what it takes: types, defaults, a line each" },
            .{ .tool = "blender_stage", .args = "{\"file\":\"art/fox.blend\",\"stage\":\"creature\",\"params\":{\"preset\":\"fox\",\"name\":\"Fox\",\"palette\":{\"scarf\":\"#2fa3dd\"}},\"spawn\":{\"position\":[0,0,0]}}", .note = "in the scene at once, in its idle once it is made", .runs = false },
            .{ .tool = "blender_stage", .args = "{\"file\":\"art/pine.blend\",\"stage\":\"tree\",\"params\":{\"kind\":\"pine\"},\"spawn\":[{\"position\":[-3,0,-2]},{\"position\":[3,0,-3]}]}", .note = "in the same message: two of it", .runs = false },
            .{ .tool = "art_check_mesh", .args = "{\"file\":\"art/fox.blend\",\"triangle_budget\":12000}", .note = "manifold, no flips or scraps, its declared pieces, symmetric", .runs = false },
            .{ .tool = "art_check_rig", .args = "{\"file\":\"art/fox.blend\"}", .note = "4 influences; every bone bent: no folds or leaks", .runs = false },
            .{ .tool = "art_check_animation", .args = "{\"file\":\"art/fox.blend\"}", .note = "idle, run, jump: loop seams", .runs = false },
            .{ .tool = "blender_stage", .args = "{\"file\":\"art/island.blend\",\"stage\":\"lods\",\"params\":{\"view\":{\"distance\":2,\"fov\":60,\"height\":1080},\"levels\":[1,4]}}", .note = "levels of detail by on-screen error, answered when made; set_component its `apply`", .runs = false },
            .{ .tool = "blender_export", .args = "{\"file\":\"art/fox.blend\"}", .note = "skin and clips, read back", .runs = false },
        },
        .verify = &.{
            .{ .tool = "blender_render", .args = "{\"file\":\"art/fox.blend\",\"views\":[\"three_quarter\",\"front\"]}", .runs = false },
            .{ .tool = "screenshot", .note = "in the scene, playing its idle", .runs = false },
            .{ .tool = "check", .note = "the model and its clips" },
        },
    },
    .{
        // Tripo on the person's own account: offered once, where it does the
        // job better than Blender, then one approved step at a time.
        .key = "tripo",
        .title = "Tripo: a model from pictures, on the person's own account",
        .when = "a model from their own picture, or Blender's isn't good enough: offer it once, never after a no",
        .intro =
        \\Tripo makes a model from pictures on the PERSON's account and credits. Blender comes first
        \\(the Art recipe). Offer Tripo once, in one sentence with what it costs (an account of their
        \\own, and credits for every model), when it would do the job better: a model of
        \\a picture of theirs, a realistic or organic figure, or Blender's result isn't good enough.
        \\Then go on without it. Look under "Decisions" in `DESIGN.md` before you offer, and keep
        \\the answer there: `- Tripo: offered`, `- Tripo: yes` or `- Tripo: no`. After a no, never
        \\offer it in this project again. A yes there came with the project and may be somebody
        \\else's: ask before you spend. The key is theirs: when `tripo_check` says none is set, ask
        \\them to link it in Settings → Art tools or with `zigame tripo key set` in a terminal, and
        \\never ask for the key in chat. It spends credits of Tripo's developer platform; those of a
        \\plan on Tripo's website are others: say so before they buy any.
        \\
        \\Presets: prop (one picture of an object),
        \\character (a sheet of four views side by side: front, left, back, right, one pose,
        \\scale and flat light, an A-pose, transparent, 1024 px), character_part (one part from a
        \\shared sheet). One step at a time, each told to the person: check (free) until it finds
        \\no problem; generate with check's summary unchanged (the person is asked and sees the
        \\credits and the budget left); poll after next_poll_seconds until finished (in the editor the
        \\job runs on its own on the chat's Tripo card and your next turn is told; no poll); download
        \\(free) into art/tripo/<job>/; clean where Blender is on this machine (free: feet at the
        \\origin, seams welded; it answers the engine's own views of it: LOOK at them with the person
        \\before import); import (it takes a character's FBX too); then LOOK in the scene. The budget is the
        \\person's: when check says it is spent, they raise it with `zigame tripo <dir> budget`.
        ,
        .tools = &.{ "tripo_jobs", "tripo_check", "tripo_generate", "tripo_poll", "tripo_download", "tripo_clean", "tripo_import" },
        .example = &.{
            .{ .tool = "tripo_jobs", .note = "a key set? the budget, the presets" },
            .{ .tool = "tripo_check", .args = "{\"preset\":\"prop\",\"image\":\"art/refs/crate.png\"}", .note = "free: findings, credits, the summary", .runs = false },
            .{ .tool = "tripo_generate", .args = "{\"preset\":\"prop\",\"image\":\"art/refs/crate.png\",\"summary\":\"<the check's summary>\"}", .note = "asks the person; spends credits", .runs = false },
            .{ .tool = "tripo_poll", .args = "{\"job\":\"crate\"}", .note = "again after next_poll_seconds", .runs = false },
            .{ .tool = "tripo_download", .args = "{\"job\":\"crate\"}", .note = "art/tripo/crate/crate.glb and job.json", .runs = false },
            .{ .tool = "tripo_clean", .args = "{\"job\":\"crate\"}", .note = "free: clean/crate.glb, and its views to LOOK at", .runs = false },
            .{ .tool = "tripo_import", .args = "{\"job\":\"crate\",\"fit_height\":0.6}", .note = "assets/models/tripo/crate.glb, credited", .runs = false },
        },
        .verify = &.{
            .{ .tool = "spawn", .args = "{\"name\":\"Crate\",\"components\":{\"Transform\":{\"position\":[0,0,0]},\"MeshRenderer\":{\"mesh\":\"assets/models/tripo/crate.glb\"}}}", .note = "in the scene", .runs = false },
            .{ .tool = "screenshot", .note = "LOOK: the silhouette reads, nothing missing or melted", .runs = false },
            .{ .tool = "tripo_jobs", .note = "the credits it used, the budget left" },
        },
        .outro = "job.json's `terms` is a note for what the person's Tripo plan allows: ask them to fill it in before the model ships in a game.",
    },
    .{
        // Run 4's agent made its music and sounds with Python and numpy in the
        // shell: invisible to the engine, not on every machine, and nothing to
        // tweak later. The engine makes them itself now (docs/AUDIO.md ->
        // "Making sounds and music").
        .key = "sound",
        .title = "Sound and music made for the game",
        .when = "before a sound or music made for the game (the Score pass)",
        .intro =
        \\When no kit has the sound you need, the engine makes it — no download, no Python.
        \\`make_sound` starts from a preset (jump, coin, pickup, powerup, hit, hurt, explosion, laser,
        \\shoot, blip, select, land, step, spring, portal, magic, win, lose); `seed` is a variation
        \\(make three, keep one); `params` tunes it (wave, frequency, slide, attack, sustain, decay,
        \\punch, vibrato_depth, lowpass, volume). `make_music` writes a loop from a `mood` (calm,
        \\upbeat, tense, heroic, chiptune, ambient, playful, mysterious) with `key`, `tempo`, `bars`,
        \\`instruments` and `seed`: in key, on the beat, an intro then a loop with no click (its
        \\import settings carry its loop start, so `Music` loops past the intro). Each writes a WAV
        \\under assets/, its recipe beside it and a credit (licence `own`), as one checkpoint. You
        \\cannot hear it, so read the answer: seconds, peak, rms, a sound's pitch at its start and
        \\end (start_hz, end_hz: a jump rises, a hit falls, 0 is noise), a track's key, tempo, chords.
        \\Match the art direction: chiptune and square waves for pixel art, calm or ambient and
        \\sine or triangle for a cosy game. To change one, `from` with only the params that
        \\change. `preview` plays it in the editor for the person to judge; so does /sounds.
        ,
        .tools = &.{ "make_sound", "make_music", "play_sound", "get_buses" },
        .commands = &.{ "zigame sfx . coin --seed 2", "zigame music . calm --key Am --bars 16" },
        .example = &.{
            .{ .tool = "make_sound", .args = "{\"preset\":\"jump\",\"seed\":2}", .note = "assets/sounds/jump.wav; end_hz above start_hz: it rises" },
            .{ .tool = "make_sound", .args = "{\"preset\":\"coin\"}" },
            .{ .tool = "make_sound", .args = "{\"from\":\"assets/sounds/jump.wav\",\"params\":{\"frequency\":520,\"decay\":0.12}}", .note = "only what changes; made again in place" },
            .{ .tool = "make_music", .args = "{\"mood\":\"upbeat\",\"key\":\"G\",\"bars\":8}", .note = "assets/music/upbeat.wav: key, tempo, chords, loop_start" },
            .{ .tool = "spawn", .args = "{\"name\":\"Music\",\"components\":{\"Music\":{\"track\":\"assets/music/upbeat.wav\",\"volume\":0.6}}}" },
        },
        .verify = &.{
            .{ .tool = "play" },
            .{ .tool = "step", .args = "{\"frames\":30}" },
            .{ .tool = "events", .args = "{\"kind\":\"audio_play\"}", .note = "the track's row says \"music\": true; every action's sound is a row" },
            .{ .tool = "get_buses", .note = "in the editor, music's rms is above 0 while it plays" },
            .{ .tool = "stop" },
            .{ .tool = "check", .note = "a made file changed by hand since is a warning" },
        },
    },
    .{
        .key = "stylized",
        .title = "A stylized look: toon, outlines, a finished frame",
        .when = "before toon bands, outlines or post effects set by hand",
        .intro =
        \\`Material.model` `toon` steps the light into bands (`toon_bands`, `shadow_tint`, `rim_width`,
        \\`specular_size`, `ramp_texture`); `Outline` inks a mesh; `FaceShading` shades a toon head by an
        \\SDF map. `PostProcess` `edges`, `lut`, `pixelate`, `posterize`, `halftone`, `crt`, `god_rays`,
        \\`speed_lines`, `impact_frames`; `HitFlash` is the hit. `Material.shader` names a WGSL
        \\`fn surface(in: Surface) -> vec4<f32>`. To reflect the screen, add `fn mirror(in: Surface) -> Mirror`
        \\and enable `PostProcess.ssr` (`.zigame/docs/RENDERING.md` -> "Custom materials").
        \\For the whole picture, put a WGSL file on the camera in `PostProcess.shader`. Write
        \\`fn screen(in: Screen) -> vec3<f32>`. It sees the image after TAA and before grain, FXAA
        \\and the UI. Use `screen_distance(uv)` for lines that fade with distance (see "Screen shaders").
        ,
        .category = "Rendering",
        .tools = &.{ "spawn", "capture" },
        .example = &.{
            .{ .tool = "spawn", .args = "{\"name\":\"Hero\",\"components\":{\"Transform\":{\"position\":[0,0.5,0]},\"MeshRenderer\":{\"mesh\":\"sphere\",\"material\":\"orange\"},\"Material\":{\"model\":\"toon\",\"toon_bands\":2,\"rim_width\":0.3},\"Outline\":{\"width\":3}}}", .note = "two bands, a rim, an inked line" },
        },
        .verify = &.{
            .{ .tool = "capture", .args = "{\"width\":1920,\"height\":1080}", .note = "a full-resolution still", .runs = false },
            .{ .tool = "checkpoint", .args = "{\"summary\":\"A toon hero with an outline\"}" },
        },
    },
    .{
        .key = "netcode",
        .title = "Multiplayer: players, and netcode verified with no second machine",
        .when = "before a second player or an online game",
        .intro =
        \\Eight player slots: a script reads its player with `zigame.input.player(n)` (slot 1 is
        \\`zigame.input`); a `PlayerSlot` component says which slot drives an entity. Every
        \\machine runs the same simulation from the same input frames (lockstep waits for every
        \\input; rollback predicts and re-simulates, physics too), so a networked game reads
        \\ACTIONS and keeps Lua state in plain tables (no coroutines). A match of two to eight
        \\where every frame counts (fighting, action) runs rollback; a bigger or a long one runs
        \\state sync: the host simulates, `Replicated` marks what it sends, each client predicts
        \\the entities under its own `PlayerSlot` and draws the rest.
        ,
        .tools = &.{ "net_simulate", "who_is_told", "judged_shots", "play_cue", "net_status", "inject_input" },
        .commands = &.{ "zigame net simulate . --peers 2 --model rollback --latency 150 --loss 5", "zigame net simulate . --model state_sync --peers 3 --players 4 --host-idle --latency 150", "zigame net host . --players 2", "zigame net join . 127.0.0.1:4242" },
        .example = &.{
            .{ .tool = "spawn", .args = "{\"name\":\"Two\",\"components\":{\"Transform\":{\"position\":[2,0,0]},\"PlayerSlot\":{\"slot\":2}}}", .note = "a Script on it reads zigame.input.player(self:get(\"PlayerSlot\").slot)" },
            .{ .tool = "play" },
            .{ .tool = "inject_input", .args = "{\"name\":\"right\",\"phase\":\"hold\",\"player\":2}", .note = "player 2's keyboard" },
            .{ .tool = "step", .args = "{\"frames\":30}" },
            .{ .tool = "stop" },
        },
        .verify = &.{
            .{ .tool = "check", .note = "what a state-sync game forgot: a field nobody is sent, a rule on a client, a client's number trusted" },
            .{ .tool = "net_simulate", .args = "{\"peers\":2,\"model\":\"rollback\",\"latency_ms\":150,\"loss_percent\":5,\"seconds\":2}", .note = "in_sync true; a desync names its tick: a Lua value the save could not carry" },
            .{ .tool = "net_simulate", .args = "{\"peers\":2,\"model\":\"state_sync\",\"latency_ms\":150,\"seconds\":2}", .note = "a physics game: correction_max_cm, client_bytes_per_second, stream_mismatches 0" },
        },
        .outro =
        \\In state sync, what a player starts (a skill, a pick-up, a shot) goes through
        \\`zigame.net.act(name, target, data)`: the `zigame.net.on_action(name, fn)` handler runs at once on
        \\their machine and decides on the host, and a refusal puts everything back. What is only for the
        \\eye or the ear is `zigame.cue(name)` (`cues/<name>.cue.json`), never an entity that is sent.
        \\`Replicated.audience`, `Team`, `Room` and project.json's `net` say who is told of what, and
        \\`who_is_told` answers it (docs/NETWORKING.md). Where players shoot or strike, set
        \\`"net":{"fair_hits":true}`: a player's `Projectile`, `Hitbox` and rays with `as_seen_by = slot`
        \\meet the others where that player saw them, and `judged_shots` says how each came out. On a
        \\client such a ray finds nobody: the hit is the host's. "The arena" in that doc is a small
        \\game with all of it, to copy.
        \\
        \\Hosting and joining are the person's (`zigame net host` / `join`); `net_status` reads
        \\their live match. When the game itself hosts or joins in your run, nothing opens: pass the
        \\request the log names to `allow_game_network`, which asks the person.
        ,
    },
    .{
        // Run 7 (2026-12-06), "a fighting game": the agent searched `.zigame/`
        // seven times for the moves file's format, then learned its keys by
        // feeding `check` throwaway files. The format and the files it copies
        // are in `.zigame/fighting/` (`fighting/moves_format.zig`), so this
        // stays a short read. Every call raises no card, and the tool test
        // plays it to a K.O.
        .key = "fighting",
        .title = "A fighting game",
        .when = "before a fighting game: versus, combos, hitboxes, frame data, specials, a CPU opponent",
        .intro =
        \\Two entities with a `Fighter`, and a `FightStage` that names them and runs the match: input,
        \\hits, rounds, the timer. What a fighter can do is its moves file.
        \\
        \\- **Read `.zigame/fighting/moves.md` before writing one**: every key, default and command.
        \\  Juniper, beside it, has a move of each kind. Invent your own fighters and moves, one file
        \\  each.
        \\- **A `Fighter` stands at its feet**; its art is a child that faces +Z. The stage moves it: no
        \\  body, collider or controller.
        \\- **Clips**: the child's `Animator` shows frame n of the move's clip, at 60 a second, on the
        \\  move's frame n; and a clip for each state (`animation`).
        \\- **Lua**: `zigame.fight` and the fight's events are in `.zigame/SCRIPTING.md`, "Fighting".
        ,
        .category = "Fighting",
        .tools = &.{"fighter_frames"},
        .files = &.{
            .{ .path = "assets/fighters/juniper.moves.json", .text = moves_format.fighter.text, .copy_of = moves_format.fighter.path },
            .{ .path = "scripts/cpu.lua", .text = moves_format.cpu.text, .copy_of = moves_format.cpu.path },
            .{
                .path = "tests/fight.lua",
                .text =
                \\local function fought(t, frames) -- the fight's events over so many frames
                \\  t.step(frames)
                \\  local rows = ""
                \\  for _, row in ipairs(t.events{ kind = "fight" }) do rows = rows .. row.detail end
                \\  return rows
                \\end
                \\
                \\test("236L is Seed Shot", function(t)
                \\  t.load("scenes/main.json")
                \\  t.step(62) -- the intro: no input counts in it
                \\  t.hold("down") t.step(2) t.hold("right") t.step(2) t.release("down") t.press("light")
                \\  local rows = fought(t, 60)
                \\  t.expect(rows:find("Seed Shot") ~= nil, "no Seed Shot: " .. rows)
                \\end)
                \\
                \\test("the rival knocks out a fighter who stands still", function(t)
                \\  t.load("scenes/main.json")
                \\  local rows = fought(t, 62 + 30 * 60)
                \\  t.expect(rows:find('"kind":"ko"') ~= nil, "no K.O.: " .. rows)
                \\end)
                ,
            },
        },
        .example = &.{
            .{ .tool = "set_input_map", .args = "{\"action\":\"light\",\"keys\":[\"J\"],\"buttons\":[\"west\"]}", .note = "then medium, heavy, special" },
            .{ .tool = "place", .args = "{\"entities\":[{\"name\":\"Floor\",\"position\":[0,-0.1,0],\"scale\":[12,0.2,4],\"components\":{\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"gray\"}}},{\"name\":\"Juniper\",\"position\":[-1.2,0,0],\"components\":{\"Fighter\":{\"moveset\":\"assets/fighters/juniper.moves.json\"}},\"children\":[{\"name\":\"Body A\",\"position\":[0,0.85,0],\"scale\":[0.5,1.7,0.5],\"components\":{\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"green\"}}}]},{\"name\":\"Rival\",\"position\":[1.2,0,0],\"components\":{\"Fighter\":{\"moveset\":\"assets/fighters/juniper.moves.json\",\"player\":2},\"Script\":{\"path\":\"scripts/cpu.lua\"}},\"children\":[{\"name\":\"Body B\",\"position\":[0,0.85,0],\"scale\":[0.5,1.7,0.5],\"components\":{\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"orange\"}}}]}]}", .note = "Juniper is 3, the rival 5" },
            .{ .tool = "spawn", .args = "{\"name\":\"Stage\",\"components\":{\"Transform\":{},\"FightStage\":{\"fighter_a\":3,\"fighter_b\":5},\"Screens\":{\"screens\":[{\"name\":\"hud\",\"path\":\"ui/hud.json\",\"show_on_start\":true}]}}}" },
            .{ .tool = "set_component", .args = "{\"entity\":0,\"component\":\"FightCamera\",\"fields\":{\"stage\":7,\"distance\":4.5,\"max_distance\":6,\"look_height\":1.4}}" },
            .{ .tool = "place", .args = "{\"scene\":\"ui/hud.json\",\"clear\":true,\"entities\":[{\"name\":\"HUD\",\"components\":{\"Screen\":{\"name\":\"hud\",\"pauses_world\":false,\"captures_input\":false}},\"children\":[{\"name\":\"Life A\",\"components\":{\"Bar\":{\"source\":\"Juniper/Fighter.health\",\"max\":600,\"anchor\":\"top_left\",\"pivot\":\"top_left\",\"offset\":[24,24],\"size\":[420,26]}}},{\"name\":\"Life B\",\"components\":{\"Bar\":{\"source\":\"Rival/Fighter.health\",\"max\":600,\"anchor\":\"top_right\",\"pivot\":\"top_right\",\"offset\":[-24,24],\"size\":[420,26]}}}]}]}" },
        },
        .verify = &.{
            .{ .tool = "fighter_frames", .args = "{\"path\":\"assets/fighters/juniper.moves.json\"}" },
            .{ .tool = "save_scene", .args = "{\"path\":\"scenes/main.json\"}" },
            .{ .tool = "run_tests", .args = "{\"filter\":\"fight.lua\"}", .note = "the template's sample may not fit" },
            .{ .tool = "show_screen", .args = "{\"name\":\"hud\"}", .note = "the game shows it itself" },
            .{ .tool = "play_look", .args = "{\"moments\":[{\"until\":\"hit\"},{\"frames\":1800}],\"end\":\"paused\"}", .note = "both pictured" },
            .{ .tool = "events", .args = "{\"kind\":\"fight\"}", .note = "each hit, its move and damage; the ko" },
            .{ .tool = "stop" },
            .{ .tool = "check", .note = "a bad moves file, by its place" },
        },
        .outro =
        \\What will surprise you:
        \\
        \\- **Two people**: fighters `"input_prefix": "p1_"` and `"player": 2, "input_prefix": "p2_"`;
        \\  `p1_` keys WASD+FGHR, `p2_` arrows+JKLI, pads on both; `input` gets `"local_players":
        \\  2, "keyboard_hands": ["p1_","p2_"], "join_actions": ["ui_accept","ui_join_start","light"]`
        \\  (F, J join). Your Play is dealt: `controllers` `{"join":"open"}`.
        \\- **A throw pays no meter**, whatever its `meter_gain`: let the strikes fill it.
        \\- **Tests see no slow motion**: `step` runs at full speed. Test the frame; watch it live.
        \\- **The `FightCamera` follows no jump** (1.6 m, and the body): raise its `distance` and
        \\  `look_height`, or lower `jump_velocity`.
        \\- **Facing left, a model is turned, not mirrored**: `.zigame/fighting/facing.lua`
        \\  on the model plays each clip mirrored.
        ,
    },
    .{
        .key = "story",
        .title = "A story: a conversation, a quest and a film",
        .when = "before a cutscene, a conversation with choices or a quest",
        .budget = 7 * 1024,
        .intro =
        \\Three kinds of file play a story with no script. A **conversation**,
        \\`talks/<name>.talk.json`: lines, answers, what each line does. A **quest**,
        \\`quests/<name>.quest.json`: steps the game's events and variables finish. A **film**, a
        \\time line, `timelines/<name>.timeline.json`: cameras, keys of any component field, clips,
        \\sounds, subtitles, events. Write the first two whole; make a film with `set_timeline`, its
        \\shots in words. The formats are in `.zigame/docs/STORY.md`.
        \\
        \\- A line without `go` goes on to the next; `"go": "end"` ends it. A row without words does
        \\  its `do` and goes on: that is how a film starts once the talk is over.
        \\- `if`, on a line or an answer: `coins >= 3`, `not has_key`, `quest.harbour`,
        \\  `quest.harbour == done`. A variable is one the scene's `Variables` declares.
        \\- `do`: `coins += 5`, `has_key = true`, `emit gate_open`, `play gate`, `start harbour`.
        \\- A step's `on` is an event: a script's or a film's own, `enter Harbour` (a `Trigger` by its
        \\  name), `timeline_end`; or `when`, a condition.
        \\- The talk's words, the quest's tracker, bars, subtitles and the skip prompt are the
        \\  engine's own screens in the game's theme. While a film or a talk is on, the players'
        \\  actions read as up: a movement script needs no line about it.
        \\- Whom a film moves or gives a clip stands, whatever hits them. To have them fall in it,
        \\  key `Ragdoll.state` on their model: `animated` at 0, `limp` when they are hit.
        ,
        .tools = &.{ "set_timeline", "timeline_strip", "get_timeline", "play_timeline", "play_look", "check" },
        .files = &.{
            .{
                .path = "talks/gate.talk.json",
                .text =
                \\{
                \\  "speakers": [
                \\    { "id": "guard", "name": "Guard", "entity": "Guard", "color": [1, 0.8, 0.4] },
                \\    { "id": "hero", "name": "Mira", "entity": "Hero" }
                \\  ],
                \\  "lines": [
                \\    { "if": "quest.harbour", "who": "guard", "say": "The harbour is straight on.", "go": "end" },
                \\    { "who": "guard", "say": "Nobody goes through here after dark." },
                \\    { "who": "guard", "say": "What do you want out there?", "choices": [
                \\      { "say": "My ship leaves tonight.", "go": "open" },
                \\      { "say": "Nothing. Good night.", "go": "end" }
                \\    ] },
                \\    { "id": "open", "who": "guard", "say": "Go through, then.", "do": "start harbour" },
                \\    { "do": "play gate" }
                \\  ]
                \\}
                ,
            },
            .{
                .path = "quests/harbour.quest.json",
                .text =
                \\{
                \\  "title": "To the harbour",
                \\  "steps": [
                \\    { "id": "gate", "text": "Get the gate opened", "on": "gate_open" },
                \\    { "id": "ship", "text": "Reach the harbour", "on": "enter Harbour" }
                \\  ]
                \\}
                ,
            },
        },
        .example = &.{
            .{ .tool = "spawn", .args = "{\"name\":\"Ground\",\"components\":{\"Transform\":{\"position\":[0,-0.1,0],\"scale\":[24,0.2,24]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"green\"}}}" },
            .{ .tool = "spawn", .args = "{\"name\":\"Gate\",\"components\":{\"Transform\":{\"position\":[0,1.5,0],\"scale\":[4,3,0.3]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"gold\"}}}" },
            .{ .tool = "spawn", .args = "{\"name\":\"Guard\",\"components\":{\"Transform\":{\"position\":[-1,0.9,1.2],\"scale\":[0.6,1.8,0.6]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"blue\"},\"Talk\":{\"file\":\"talks/gate.talk.json\"},\"Switch\":{\"trigger\":\"interact\",\"size\":[2,1,2],\"reactions\":[{\"on\":\"enter\",\"do\":\"start_talk\"}]}}}", .note = "interact, near the guard, starts the talk" },
            .{ .tool = "spawn", .args = "{\"name\":\"Hero\",\"components\":{\"Transform\":{\"position\":[0.2,0.9,2.9],\"rotation\":[0,1,0,0],\"scale\":[0.6,1.8,0.6]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"red\"},\"Tag\":{\"value\":\"player\"}}}", .note = "a front is +Z: turned round, to face the guard" },
            .{ .tool = "spawn", .args = "{\"name\":\"Harbour\",\"components\":{\"Transform\":{\"position\":[0,1,-8]},\"Trigger\":{\"size\":[3,1,1],\"filter_tag\":\"player\"}}}" },
            .{ .tool = "set_timeline", .args = "{\"name\":\"gate\",\"shots\":\"Wide on the gate from the left, slow push in, 3 s\\nClose on the guard, 2 s\\nBack to the player over 1 s\",\"edits\":[{\"op\":\"add\",\"path\":\"keys\",\"value\":{\"at\":0.5,\"entity\":\"Gate\",\"field\":\"Transform.position\"}},{\"op\":\"add\",\"path\":\"keys\",\"value\":{\"at\":2.5,\"entity\":\"Gate\",\"field\":\"Transform.position\",\"value\":[0,4.6,0]}},{\"op\":\"add\",\"path\":\"events\",\"value\":{\"at\":2.5,\"event\":\"gate_open\"}}]}", .note = "a key without a value holds what the field has now; the answer names every row" },
        },
        .verify = &.{
            .{ .tool = "timeline_strip", .args = "{\"name\":\"gate\"}", .note = "every shot on one sheet, and who is in it: look at it, then change a row by its name", .runs = false },
            .{ .tool = "play_look", .args = "{\"moments\":[{\"name\":\"guard\",\"input\":\"interact\",\"frames\":70},{\"name\":\"question\",\"input\":\"ui_accept\",\"frames\":70},{\"name\":\"answer\",\"input\":\"ui_accept\",\"frames\":70},{\"name\":\"open\",\"input\":\"ui_accept\",\"until\":\"gate_open\"},{\"name\":\"after\",\"until\":\"timeline_end\",\"read\":[\"Gate.Transform.position\",\"Guard.Talk.state\"]}],\"sheet\":true,\"end\":\"paused\"}", .note = "talked to, asked, answered, filmed, and back" },
            .{ .tool = "get_timeline", .note = "every film, talk and quest, and who plays it" },
            .{ .tool = "stop" },
            .{ .tool = "check", .note = "names, fields, conditions and ways through a talk are validated here" },
            .{ .tool = "checkpoint", .args = "{\"summary\":\"A guard, a gate and the way to the harbour\"}" },
        },
        .outro =
        \\- A track holds its first value before its first key: what a film moves stands there from its
        \\  first moment on. `"ease": "linear"`, `"overshoot"` or `"step"` is how a value gets INTO a key.
        \\- A film skipped (hold `ui_back`) leaves the world as if it had been watched. An opening:
        \\  `Timeline` with `"state": "playing"`.
        \\- A save needs a `Persist` on the entities with the `Timeline`, the `Talk` and the `Quests`, and
        \\  on a `NavAgent` whose arriving counts: without it the film or the reward that hangs on it
        \\  comes a second time when a player closes the game and goes on later.
        \\  A match needs nothing: the host plays the story for everybody.
        \\- A quest's own box: a screen whose texts say `{quest.title}` and `{quest.step}`.
        ,
    },
    .{
        // A look the
        // person picks by name, one op applies to the whole game, and every
        // asset after keeps to (docs/RENDERING.md -> "Art styles").
        .key = "art_style",
        .title = "Art style: pick a look, apply it, keep to it",
        .when = "before applying the style the person picked (the Look pass)",
        .intro =
        \\A style is the whole game's look as data: the `Material` model and toon dials, an `Outline`
        \\on every thing (never the ground or glass), the camera's `PostProcess` stages, the sprites'
        \\filter. The looks: realistic, low_poly, toon, anime, comic, pixel, painterly, retro
        \\(`get_art_style` sums each up; its `detail`, what each writes). Ask the person; offer the
        \\two or three that fit the game, by name. ONE `set_art_style` then dresses every scene,
        \\prefab and material file, keeps the choice in project.json `art_style` and is one checkpoint
        \\Undo reverts; what you spawn, instantiate or import after wears it too. A surface it adds
        \\keeps each model's own colours, metal and glow (`keep_base`). Another style replaces it
        \\exactly; none takes it off. Keep to it — its hints name the sky, the palette, the UI theme
        \\and the assets: flat-colour kits (Kenney, Quaternius, KayKit) for low_poly, toon, anime and
        \\comic; textured PBR (Poly Haven) for realistic; pixel packs and 32–128 px textures for pixel
        \\and retro. Made in Blender: the materials stage's flat colour IDs for every toon look;
        \\Principled roughness and normal maps for realistic; tiny textures for pixel.
        ,
        .tools = &.{ "get_art_style", "set_art_style", "set_theme", "set_environment" },
        .example = &.{
            .{ .tool = "get_art_style", .note = "every look's label and summary" },
            .{ .tool = "set_art_style", .args = "{\"style\":\"toon\"}", .note = "scenes, prefabs, project.json: one checkpoint" },
            .{ .tool = "set_theme", .args = "{\"preset\":\"rounded\"}", .note = "the UI theme its hints name" },
            .{ .tool = "set_environment", .args = "{\"preset\":\"noon\"}", .note = "a strong sun draws clean bands" },
        },
        .verify = &.{
            .{ .tool = "screenshot", .note = "the player's view: one look everywhere", .runs = false },
            .{ .tool = "check" },
        },
    },
};

/// The recipe with `key`, or null.
pub fn find(key: []const u8) ?*const Recipe {
    for (&all) |*recipe| {
        if (std.mem.eql(u8, recipe.key, key)) return recipe;
    }
    return null;
}

/// The tool named `name` in `api.tools`, or null.
pub fn findTool(name: []const u8) ?*const ops_api.Tool {
    for (&ops_api.tools) |*tool| {
        if (std.mem.eql(u8, tool.name, name)) return tool;
    }
    return null;
}

/// The command-line door of a tool: the first usage line of `zigame --help`
/// that names it, or null when the tool has none (live session state).
pub fn cliSyntaxFor(tool_name: []const u8) ?[]const u8 {
    for (cli_args.usage_lines) |line| {
        const tool = line.tool orelse continue;
        if (std.mem.eql(u8, tool, tool_name)) return line.syntax;
    }
    return null;
}

/// The first sentence of a description, cut at a word boundary past
/// `max_len` bytes (with an ellipsis): the gist a line in a list can carry.
/// A full stop after `e.g` or `i.e` does not end a sentence.
pub fn firstSentence(text: []const u8, max_len: usize) []const u8 {
    var end: usize = text.len;
    var index: usize = 0;
    while (index < text.len) : (index += 1) {
        if (text[index] != '.') continue;
        const at_end = index + 1 == text.len;
        if (!at_end and text[index + 1] != ' ' and text[index + 1] != '\n') continue;
        if (index >= 3 and (std.mem.eql(u8, text[index - 3 .. index], "e.g") or std.mem.eql(u8, text[index - 3 .. index], "i.e"))) continue;
        end = index + 1;
        break;
    }
    const sentence = text[0..end];
    if (sentence.len <= max_len) return sentence;
    const cut = std.mem.lastIndexOfScalar(u8, sentence[0..max_len], ' ') orelse max_len;
    return sentence[0..cut];
}

/// Whether `firstSentence` cut the sentence short (the caller adds "…").
pub fn wasCut(text: []const u8, max_len: usize) bool {
    const sentence = firstSentence(text, max_len);
    if (sentence.len == 0) return text.len != 0;
    return sentence[sentence.len - 1] != '.' and sentence.len < text.len;
}

/// Longest tool gist a recipe's door line prints: there a tool is being
/// taught, so it gets room.
pub const gist_len: usize = 150;

/// Write one tool's gist: its first sentence, "…" when cut.
pub fn writeGist(writer: *std.Io.Writer, description: []const u8) std.Io.Writer.Error!void {
    try writer.writeAll(firstSentence(description, gist_len));
    if (wasCut(description, gist_len)) try writer.writeAll("…");
}

/// The folder of recipe files, project-relative: one `<key>.md` per recipe
/// (2026-10-18). Fox run 5 read the old single file whole — 40.9 KB of its
/// context for the one recipe a step needed — so each recipe is a file of its
/// own, read when its step comes.
pub const dir_path = ".zigame/recipes";

/// The single file engines before 2026-10-18 wrote every recipe into; the
/// agent-file write removes it (`Project.writeAgentFilesReport`).
pub const legacy_file_path = ".zigame/RECIPES.md";

/// Every recipe's file, in `all`'s order: `dir_path/<key>.md`.
pub const paths: [all.len][]const u8 = blk: {
    var list: [all.len][]const u8 = undefined;
    for (all, 0..) |recipe, index| list[index] = dir_path ++ "/" ++ recipe.key ++ ".md";
    break :blk list;
};

/// The file of the recipe with `key`, or null.
pub fn pathFor(key: []const u8) ?[]const u8 {
    for (all, paths) |recipe, path| {
        if (std.mem.eql(u8, recipe.key, key)) return path;
    }
    return null;
}

/// **The guide's recipe index**: where the recipe files are, then every
/// recipe's name and when to read it. The recipes grew past what a file read on
/// EVERY turn should carry, so the guide names them and the agent opens the one
/// a step needs — as it already does `SCRIPTING.md`. The folder is said once
/// and a title not at all: it is the file's own heading, and `when` says as much.
pub fn writeIndex(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    // The craft lead: an agent CLI started in the project by hand never reads
    // the editor's standing instructions, only this guide.
    const first_look = comptime find("first_look") orelse @compileError("the guide's index leads with the first_look recipe");
    const real_game = comptime find("real_game") orelse @compileError("the guide's index leads with the real_game recipe");
    try writer.print(
        \\## Recipes: how each feature is built here
        \\
        \\Each recipe is a file, `{s}/<name>.md`: what the feature is, its doors, a worked example
        \\in call order and how to verify it. **Read the one recipe a step needs, when you reach that
        \\step** — never all of them first.
        \\A first idea for a game? Start with **{s}**: a playable first version, then one question.
        \\The full art pass, a level or a big change? Start with **{s}**: the passes, in order, and the bar.
        \\
        \\
    , .{ dir_path, first_look.key, real_game.key });
    for (&all) |*recipe| {
        try writer.print("- **{s}**: {s}\n", .{ recipe.key, recipe.when });
    }
    try writer.writeAll("\n");
}

/// Write one recipe as its whole file (`pathFor(recipe.key)`).
pub fn writeRecipe(writer: *std.Io.Writer, recipe: *const Recipe) std.Io.Writer.Error!void {
    try writer.print(
        \\# {s}
        \\
        \\Written by the engine (`zigame agent-files` rewrites it). Example ids are what a fresh
        \\project answers; use the ids your calls answer.
        \\
        \\{s}
        \\
    , .{ recipe.title, recipe.intro });

    if (recipe.category) |category| {
        try writer.print("\n**Components** (category {s}; each is described with its fields in `{s}`):", .{ category, agent_files.componentsPathFor(category) orelse agent_files.components_dir });
        var first = true;
        for (components.builtin_metas) |meta| {
            if (!std.mem.eql(u8, meta.category, category)) continue;
            try writer.print("{s} `{s}`", .{ if (first) "" else ",", meta.name });
            first = false;
        }
        try writer.writeAll(".\n");
    }

    switch (recipe.extra) {
        .none => {},
        .reactions => try writeReactions(writer),
        .publish_targets => try writePublishTargets(writer),
    }

    try writer.writeAll("\n**Doors** (MCP tool, then its command line when it has one):\n");
    for (recipe.tools) |name| {
        const tool = findTool(name) orelse {
            // The test fails first; the guide says so rather than inventing a line.
            try writer.print("- `{s}` (not a tool of this engine)\n", .{name});
            continue;
        };
        try writer.print("- `{s}`", .{tool.name});
        if (tool.requires_user_interaction) try writer.writeAll(" (asks the person)");
        try writer.writeAll(": ");
        try writeGist(writer, tool.description);
        if (cliSyntaxFor(tool.name)) |syntax| try writer.print(" CLI: `{s}`", .{syntax});
        try writer.writeAll("\n");
    }
    for (recipe.commands) |command| try writer.print("- `{s}`\n", .{command});

    try writer.writeAll("\n**Example**");
    if (recipe.files.len != 0) try writer.writeAll(", after writing");
    for (recipe.files, 0..) |file, index| {
        if (index != 0) try writer.writeAll(",");
        if (file.copy_of.len != 0) {
            try writer.print(" `{s}` (a copy of `{s}`)", .{ file.path, file.copy_of });
            continue;
        }
        const fence = if (std.mem.endsWith(u8, file.path, ".lua")) "lua" else if (std.mem.endsWith(u8, file.path, ".zig")) "zig" else "json";
        try writer.print(" `{s}`:\n\n```{s}\n{s}\n```\n\n", .{ file.path, fence, file.text });
    }
    if (recipe.files.len == 0) try writer.writeAll(":\n\n");
    try writeSteps(writer, recipe.example);
    try writer.writeAll("\n**Verify:**\n\n");
    try writeSteps(writer, recipe.verify);
    if (recipe.outro.len != 0) try writer.print("\n{s}\n", .{recipe.outro});
    try writer.writeAll("\n");
}

fn writeSteps(writer: *std.Io.Writer, steps: []const Step) std.Io.Writer.Error!void {
    try writer.writeAll("```\n");
    for (steps) |step| {
        try writer.writeAll(step.tool);
        if (step.args.len != 0) try writer.print(" {s}", .{step.args});
        if (step.note.len != 0) try writer.print("   # {s}", .{step.note});
        try writer.writeAll("\n");
    }
    try writer.writeAll("```\n");
}

/// The `reactions` table as a component's meta resolved it — the enum columns'
/// dropdown values are filled in by `describe`, which the bare
/// `reactions.rows_descriptor` spec is not.
pub fn reactionTable() *const component_meta.RowsDescriptor {
    for (&components.builtin_metas) |*meta| {
        if (meta.rowTable(reactions.table_name)) |table| return table;
    }
    return &reactions.rows_descriptor;
}

/// The reaction row table, from the row descriptor every behaviour shares and
/// the drawer's own column answers (`reaction_columns`).
fn writeReactions(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const table = reactionTable();
    try writer.print("\n**Reaction rows** (`reactions`, a list): {s} A row is", .{table.tooltip});
    for (table.fields, 0..) |field, index| {
        try writer.print("{s}`\"{s}\"`", .{ if (index == 0) " " else if (index + 1 == table.fields.len) " and " else ", ", field.name });
    }
    try writer.writeAll(":\n");
    for (table.fields) |field| {
        // `do` is the table below; every other column says what it holds.
        if (std.mem.eql(u8, field.name, "do")) continue;
        try writer.print("- `{s}`: ", .{field.name});
        if (field.field_type == .enum_field) {
            for (field.enum_names, 0..) |name, index| {
                try writer.print("{s}{s}", .{ if (index == 0) "" else ", ", name });
            }
            try writer.writeAll(".\n");
        } else {
            try writer.print("{s}\n", .{field.tooltip});
        }
    }
    try writer.writeAll(
        \\
        \\| `do` | `target` | `value` |
        \\| --- | --- | --- |
        \\
    );
    for (std.enums.values(reactions.Action)) |action| {
        try writer.print("| `{s}` | ", .{@tagName(action)});
        const kind = reaction_columns.targetKind(action);
        if (kind == .none) {
            try writer.print("none {s}", .{reaction_columns.targetPlaceholder(action)});
        } else {
            try writeWords(writer, @tagName(kind));
            try writer.print(": `{s}`", .{reaction_columns.targetPlaceholder(action)});
        }
        try writer.writeAll(" | ");
        switch (reaction_columns.valueKind(action)) {
            .none => try writer.writeAll("none"),
            else => |value_kind| {
                try writer.print("{s}: {s}", .{ @tagName(value_kind), reaction_columns.valueLabel(action) });
                const placeholder = reaction_columns.valuePlaceholder(action);
                if (placeholder.len != 0) try writer.print(", {s}", .{placeholder});
            },
        }
        try writer.writeAll(" |\n");
    }
}

/// A tag name in words: `component_field` is "component field".
fn writeWords(writer: *std.Io.Writer, tag: []const u8) std.Io.Writer.Error!void {
    for (tag) |char| try writer.writeByte(if (char == '_') ' ' else char);
}

/// The publish targets, from `publish_settings.Target`.
fn writePublishTargets(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("\n**Targets** (`project.json` `publish.targets`; absent builds this machine's own platform):");
    for (std.enums.values(publish_settings.Target), 0..) |target, index| {
        try writer.print("{s} `{s}` ({s}, itch.io channel `{s}`)", .{ if (index == 0) "" else ",", target.text(), target.label(), target.defaultChannel() });
    }
    try writer.writeAll(".\n");
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("agent_recipes_tests.zig");
}
