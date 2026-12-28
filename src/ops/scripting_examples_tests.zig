//! **The examples of docs/SCRIPTING.md run.**
//!
//! Each ```lua block of the page becomes a script of a small game: a block that
//! is a whole file as it stands, one that is a few lines of a file inside its
//! `on_start(self)`. The game has what the examples name (a player, a ledge, a
//! swarm, a pause screen, the actions they read), every action is pressed once
//! and every event they listen to is sent once, so their handlers run too. A
//! block that raises an error, or that is no longer Lua, is a failed test that
//! names its line in the page.
const std = @import("std");
const ops_mod = @import("ops.zig");
const engine_docs = @import("../project/engine_docs.zig");
const states_tests = @import("../animation/states_tests.zig");
const puppet = @import("../animation/puppet_fixture.zig");
const glb_writer = @import("../assets/glb_writer.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Example = struct {
    /// The line of the page its first line is on, counted from 1.
    line: usize,
    source: []const u8,
};

const Examples = struct {
    page: []const u8,
    at: usize = 0,
    line: usize = 1,

    fn next(self: *Examples) ?Example {
        const open = "\n```lua\n";
        const start = std.mem.indexOfPos(u8, self.page, self.at, open) orelse return null;
        const first = start + open.len;
        const end = std.mem.indexOfPos(u8, self.page, first - 1, "\n```\n") orelse return null;
        self.line += std.mem.countScalar(u8, self.page[self.at..first], '\n');
        const example: Example = .{ .line = self.line, .source = self.page[first..@max(first, end)] };
        self.line += std.mem.countScalar(u8, self.page[first .. end + 1], '\n');
        self.at = end + 1;
        return example;
    }
};

/// What a page leaves to its reader, on the script's first line so that a line
/// of an error is still a line of the page.
const readers_own =
    "local function near_the_car() return true end " ++
    "local function find_signs() return {} end " ++
    "local function open_the_gate() end " ++
    "local function register_tool(tool) assert(tool.handler({ count = 2, kind = 'bat' }).spawned == 2) end " ++
    "local function test(name, steps) assert(#name > 0 and type(steps) == 'function') end " ++
    "local guard, entity = zigame.world.find('Player'), zigame.world.find('Player') ";

/// Sends what the engine and the game's own rows would send to the handlers.
const caller =
    \\local frames = 0
    \\function on_update(self)
    \\  frames = frames + 1
    \\  if frames ~= 3 then return end
    \\  local example, coin = zigame.world.find("Example"), zigame.world.find("Coin")
    \\  zigame.emit("collision", { began = true, a = example, b = coin })
    \\  zigame.emit("hit", { source = example, value = 1 })
    \\  zigame.emit("landed", {})
    \\  zigame.emit("collect", { source = coin, value = 5 })
    \\  zigame.emit("coin:collected", { id = coin.id, value = 10 })
    \\  zigame.emit("variable", { event = "coins", value = 12 })
    \\  zigame.emit("talk_choice", { value = 1 })
    \\  zigame.emit("animation_finished", { entity = example, layer = "Arms" })
    \\  zigame.emit("animation_event", { entity = example, name = "hit", state = "Attack" })
    \\  assert(zigame.cue("boom", { at = { x = 3, y = 0, z = 0 } }))
    \\  zigame.emit("two_players", {})
    \\  zigame.emit("player_joined", { value = 2 })
    \\  zigame.emit("player_left", { value = 2 })
    \\  zigame.emit("players_joined", { value = 1 })
    \\  zigame.emit("join_cancelled", { value = 0 })
    \\  zigame.emit("leave_game", {})
    \\  zigame.emit("controller_left", { value = 1 })
    \\end
;

const main_scene =
    \\{"zigame_scene": 1, "entities": [
    \\  {"id": 0, "name": "Example", "parent": null, "components": {
    \\    "Transform": {}, "MeshRenderer": {"mesh": "assets/puppet.glb"}, "Fur": {}, "Light": {}, "Sprite": {"texture": "assets/walk.png", "frames": [4, 1]}, "Label": {"text": "-"},
    \\    "Animator": {"clip": "Stand"}, "BlendTree": {"x": 0, "motions": [{"clip": "Stand", "x": 0}, {"clip": "Walk", "x": 1}]},
    \\    "AnimationLayers": {"layers": [{"name": "Arms", "clip": "", "bones": "Spine", "loop": false}]},
    \\    "AnimationStates": {"machine": "assets/animations/hero.states.json"},
    \\    "LimbIk": {"look_bones": "Head", "limbs": [{"name": "RightHand", "bone": "RightHand"}]},
    \\    "CharacterBody": {}, "PlayerSlot": {"slot": 1}, "ParticleEmitter": {"rate": 0, "burst": 12},
    \\    "Tag": {"value": "example"}, "Script": {"path": "scripts/example.lua"}}},
    \\  {"id": 1, "name": "Player", "parent": null, "components": {"Transform": {"position": [0.5, 0, 0]}, "Tag": {"value": "player"}}},
    \\  {"id": 2, "name": "Ledge", "parent": null, "components": {"Transform": {"position": [0, 1.5, 0.4]}}},
    \\  {"id": 3, "name": "Coin", "parent": null, "components": {"Transform": {"position": [3, 0, 0]}, "Tag": {"value": "coin"}}},
    \\  {"id": 4, "name": "Camera", "parent": null, "components": {"Transform": {"position": [0, 1, 5]}, "Camera": {}, "PostProcess": {}}},
    \\  {"id": 5, "name": "Environment", "parent": null, "components": {"Environment": {}}},
    \\  {"id": 6, "name": "Swarm", "parent": null, "components": {"Transform": {"position": [4, 0, 0]}, "Crowd": {"capacity": 64, "spawn_at_start": 8, "spawn_radius": 1, "region_size": 40}}},
    \\  {"id": 7, "name": "Score", "parent": null, "components": {"Transform": {}, "Label": {"text": "Coins: 0"}}},
    \\  {"id": 8, "name": "Enemy", "parent": null, "components": {"Transform": {"position": [9, 0, 0]}, "Mover": {"speed": 1}}},
    \\  {"id": 9, "name": "Game", "parent": null, "components": {
    \\    "Variables": {"vars": [{"name": "coins", "kind": "number", "number": 0}]},
    \\    "Screens": {"pause_screen": "pause", "screens": [{"name": "title", "path": "ui/title.json"}, {"name": "pause", "path": "ui/pause.json"}, {"name": "keys", "path": "ui/keys.json"}]},
    \\    "Levels": {"levels": [{"name": "Meadow", "scene": "scenes/level1.json"}, {"name": "The Gap", "scene": "scenes/level2.json"}]}}},
    \\  {"id": 10, "name": "Caller", "parent": null, "components": {"Script": {"path": "scripts/caller.lua"}}}
    \\]}
;

const input_map =
    \\{"contexts": [{"name": "on_foot", "on": true}, {"name": "driving"}],
    \\ "Horizontal": {"kind": "axis", "keys": ["D"], "negative_keys": ["A"]},
    \\ "jump": {"keys": ["Space"]}, "fire": {"keys": ["F"]}, "grab": {"keys": ["G"]}, "interact": {"keys": ["E"]},
    \\ "use": {"keys": ["U"]}, "get_out": {"keys": ["O"]}, "fireball": {"keys": ["B"]}, "right": {"keys": ["Right"]}}
;

const actions = [_][]const u8{ "jump", "fire", "grab", "interact", "use", "get_out", "fireball" };

fn emptyScene(comptime name: []const u8) []const u8 {
    return "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"" ++ name ++ "\", \"parent\": null, \"components\": {\"Transform\": {}}}]}";
}

fn screen(comptime name: []const u8, comptime inside: []const u8) []const u8 {
    return "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"" ++ name ++ "\", \"parent\": null, \"components\": {\"Screen\": {\"name\": \"" ++ name ++ "\"}}}, " ++
        "{\"id\": 1, \"name\": \"" ++ inside ++ "\", \"parent\": 0, \"components\": {\"Text\": {\"text\": \"-\"}}}]}";
}

/// A triangle with the shapes that the examples of a face name.
fn faceGlb() ![]u8 {
    const names = [_][]const u8{ "Smile", "CheekRaise", "JawOpen", "NoseFromTheSide" };
    const moves = [_][3]f32{ .{ 0, 0.1, 0 }, .{ 0, 0, 0.1 }, .{ 0.1, 0, 0 } };
    return glb_writer.encode(allocator, &.{
        .nodes = &.{.{ .name = "Face", .mesh = 0 }},
        .roots = &.{0},
        .meshes = &.{.{
            .name = "Face",
            .primitives = &.{.{ .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } }, .indices = &.{ 0, 1, 2 }, .targets = &@as([names.len]glb_writer.Target, @splat(.{ .positions = &moves })) }},
            .target_names = &names,
        }},
    });
}

const Game = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init() !Game {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Examples", .{ .git = false });
        defer project.deinit();
        try project.writeFile(states_tests.hero_path, states_tests.hero_json);
        try project.writeFile("scenes/main.json", main_scene);
        try project.writeFile("scenes/title.json", emptyScene("Title"));
        try project.writeFile("scenes/level1.json", emptyScene("Meadow"));
        try project.writeFile("scenes/level2.json", emptyScene("Gap"));
        try project.writeFile("prefabs/hero.json",
            \\{"zigame_scene": 1, "entities": [{"id": 0, "name": "Hero", "parent": null, "components": {"Transform": {}, "PlayerSlot": {"slot": 1}}}]}
        );
        try project.writeFile("prefabs/sparks.json", emptyScene("Sparks"));
        for ([_][]const u8{ "cues/thud.cue.json", "cues/boom.cue.json" }) |path| try project.writeFile(path, "{\"effect\": \"prefabs/sparks.json\"}");
        // A film, a conversation, and a quest that is done by what `caller` sends.
        try project.writeFile("timelines/opening.timeline.json",
            \\{ "length": 0.5, "events": [ { "at": 0.2, "event": "gate_open" } ] }
        );
        try project.writeFile("talks/gate.talk.json",
            \\{ "lines": [ { "say": "Who is there?", "choices": [ { "say": "Me." }, { "say": "Nobody." } ] } ] }
        );
        try project.writeFile("quests/harbour.quest.json",
            \\{ "title": "The harbour", "steps": [ { "id": "land", "text": "Go ashore", "on": "landed" } ] }
        );
        try project.writeFile("ui/title.json", screen("title", "Heading"));
        try project.writeFile("ui/pause.json", screen("pause", "Hint"));
        try project.writeFile("ui/keys.json", screen("keys", "Notice"));
        try project.writeFile("scripts/caller.lua", caller);
        try project.setManifestKey(allocator, "input", input_map);
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(self: *Game) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Play the game with `script` as its example; how many errors it raised,
    /// each told with its line in the page.
    fn play(self: *Game, example: Example, script: []const u8) !usize {
        {
            var project = try Project.open(allocator, self.root);
            defer project.deinit();
            try project.writeFile("scripts/example.lua", script);
            // The hero, or in an example that sets shapes a face that has them.
            const glb = try if (std.mem.indexOf(u8, example.source, "_shape") != null) faceGlb() else puppet.puppetGlb(allocator);
            defer allocator.free(glb);
            try project.writeFile("assets/puppet.glb", glb);
        }
        const session = try Session.open(allocator, std.testing.io, self.root);
        defer session.deinit();
        try session.loadDefaultScene();
        session.ui_width = 1280;
        session.ui_height = 720;
        try session.startGame();
        for (0..90) |frame| {
            if (frame == 4) for (actions) |action| {
                try session.ops().injectInput(.{ .kind = .action_state, .name = action, .frames = 2 });
            };
            session.tick(Session.fixed_dt);
        }
        for (session.script_errors.items) |failure| {
            std.debug.print("docs/SCRIPTING.md:{d}: {s}: {s}\n", .{ example.line + (failure.line orelse 1) - 1, failure.path, failure.message });
        }
        return session.script_errors.items.len;
    }
};

test "scripting_examples: every Lua example of docs/SCRIPTING.md runs without an error" {
    const page = (engine_docs.find("SCRIPTING.md") orelse return error.NoPage).bytes;
    var game = try Game.init();
    defer game.deinit();
    var examples: Examples = .{ .page = page };
    var ran: usize = 0;
    var failed: usize = 0;
    while (examples.next()) |example| {
        ran += 1;
        const whole_file = std.mem.indexOf(u8, example.source, "function on_") != null;
        const script = if (whole_file)
            try std.mem.concat(allocator, u8, &.{ readers_own, example.source })
        else
            try std.mem.concat(allocator, u8, &.{ "function on_start(self) ", readers_own, example.source, "\nend\n" });
        defer allocator.free(script);
        failed += @intFromBool(try game.play(example, script) > 0);
    }
    // The page has some fifty; none found means the page is written otherwise.
    try expect(ran > 40);
    try expectEqual(@as(usize, 0), failed);
}
