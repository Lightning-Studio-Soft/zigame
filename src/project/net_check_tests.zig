//! `zigame check` on networked games, through the real `validateProject`: one
//! that tells its clients what they need raises nothing, and whatever one
//! forgot is named with its file, and its line in a script.
const std = @import("std");
const components = @import("../components/mod.zig");
const fixtures = @import("../assets/fixtures.zig");
const project_mod = @import("project.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const strings_mod = @import("../ui/strings.zig");
const ui_validate = @import("ui_validate.zig");
const validate = @import("validate.zig");
const World = @import("../ecs/world.zig").World;

const Project = project_mod.Project;
const allocator = std.testing.allocator;
const expectEqualStrings = std.testing.expectEqualStrings;

const File = [2][]const u8;
/// A thing of the scene: its name, and its components as they are written.
const Thing = [2][]const u8;

/// Hold all that `zigame check` says of a project, a line each:
/// `<severity> <path>[:<line>] <message>`, against `expected`.
fn expectSaid(things: []const Thing, files: []const File, expected: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try std.fs.path.join(arena, &.{ buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)], "proj" });
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    try project.writeFile("scenes/main.json", try sceneOf(arena, things));
    for (files) |file| {
        // A name with no ending is a key of `project.json`.
        const is_key = std.mem.indexOfScalar(u8, file[0], '.') == null;
        if (is_key) try project.setManifestKey(allocator, file[0], file[1]) else try project.writeFile(file[0], file[1]);
    }
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var text: std.Io.Writer.Allocating = .init(arena);
    const found = try validate.validateProject(allocator, &project, &registry);
    defer validate.freeDiagnostics(allocator, found);
    try list(&text.writer, found);
    var nothing_open = World.init(allocator);
    defer nothing_open.deinit();
    const table = strings_mod.Table{ .allocator = allocator };
    const of_screens = try ui_validate.diagnose(allocator, &project, &registry, &nothing_open, &table);
    defer validate.freeDiagnostics(allocator, of_screens);
    try list(&text.writer, of_screens);
    try expectEqualStrings(expected, text.written());
}

fn list(writer: *std.Io.Writer, found: []const validate.Diagnostic) !void {
    for (found) |one| {
        try writer.print("{t} {s}", .{ one.severity, one.path orelse "" });
        if (one.line) |line| try writer.print(":{d}", .{line});
        try writer.print(" {s}\n", .{one.message});
    }
}

/// A scene of a camera and `things`, whose ids are 1, 2, ….
fn sceneOf(arena: std.mem.Allocator, things: []const Thing) ![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    try text.writer.writeAll("{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Camera\",\"components\":{\"Transform\":{},\"Camera\":{}}}");
    for (things, 1..) |thing, id| try text.writer.print(",{{\"id\":{d},\"name\":\"{s}\",\"components\":{{\"Transform\":{{}},{s}}}}}", .{ id, thing[0], thing[1] });
    try text.writer.writeAll("]}");
    return text.written();
}

const numbers = "\"Variables\":{\"vars\":[{\"name\":\"coins\"}]}";
const coin = "\"Collectible\":{},\"MeshRenderer\":{\"mesh\":\"sphere\"}";

/// A player's script that leaves the game to the host.
const good_player =
    \\function on_start(self)
    \\  self.slot = self:get("PlayerSlot").slot
    \\  zigame.net.on_action("throw", function(action)
    \\    local force = math.min(tonumber(action.data.force) or 0, 10)
    \\    zigame.world.spawn_prefab("prefabs/ball.json", self:get("Transform").position)
    \\    zigame.cue("whoosh")
    \\  end)
    \\end
    \\function on_update(self, dt)
    \\  if zigame.input.player(self.slot).pressed("fire") then zigame.net.act("throw", nil, { force = 5 }) end
    \\  if zigame.net.is_host() and self.fallen then zigame.vars.add("coins", -1) end
    \\end
;

test "a networked game that tells its clients what they need raises nothing" {
    try expectSaid(&.{
        .{ "Game", numbers ++ ",\"Replicated\":{\"fields\":\"Variables\",\"always\":true}" },
        .{ "One", "\"PlayerSlot\":{\"slot\":1},\"Health\":{},\"Script\":{\"path\":\"scripts/player.lua\"},\"Replicated\":{\"fields\":\"Transform,Health.current\"}" },
        .{ "Coin", coin ++ ",\"Replicated\":{}" },
        .{ "Gate", "\"Door\":{\"link\":\"gate\"},\"Replicated\":{}" },
        .{ "Hall", "\"Room\":{\"opens_to\":\"Vault\"}" },
        .{ "Vault", "\"Room\":{\"opens_to\":\"Hall\"}" },
        .{ "Lamp", "\"Light\":{}" },
        .{ "Plate", "\"Trigger\":{\"reactions\":[{\"on\":\"enter\",\"do\":\"cue\",\"target\":\"whoosh\"}]}" },
    }, &.{
        .{ "scripts/player.lua", good_player },
        .{ "prefabs/ball.json", "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Ball\",\"components\":{\"Transform\":{},\"RigidBody\":{\"motion\":\"dynamic\"},\"Replicated\":{}}}]}" },
        .{ "cues/whoosh.cue.json", "{\"effect\":\"prefabs/ball.json\"}" },
    }, "");
}

test "a player whose parts are sent is told of: a ragdoll's root stands still" {
    try expectSaid(&.{}, &.{.{
        "scenes/main.json",
        \\{"zigame_scene":1,"entities":[
        \\ {"id":0,"name":"Camera","components":{"Transform":{},"Camera":{}}},
        \\ {"id":1,"name":"One","components":{"Transform":{},"PlayerSlot":{"slot":1}}},
        \\ {"id":2,"name":"Body","parent":1,"components":{"Transform":{}}},
        \\ {"id":3,"name":"Arm","parent":2,"components":{"Transform":{},"Replicated":{}}},
        \\ {"id":4,"name":"Two","components":{"Transform":{},"PlayerSlot":{"slot":2}}},
        \\ {"id":5,"name":"Hat","parent":4,"components":{"Transform":{}}}]}
    }},
        \\warn scenes/main.json a player nobody is told of: Two (PlayerSlot). The others see it stand where the scene has it: add a Replicated
        \\
    );
}

test "the game's numbers stand somewhere, and whoever is far from there is not told of them" {
    try expectSaid(&.{
        .{ "Game", numbers ++ ",\"Replicated\":{\"fields\":\"Variables\"}" },
        .{ "Coin", coin ++ ",\"Replicated\":{}" },
        .{ "Hall", "\"Room\":{}" },
    }, &.{},
        \\warn scenes/main.json "Game" (id 1) holds the game's numbers and stands somewhere, so a player far from it, in another room or out of its sight is not told of them: turn its Replicated.always on
        \\
    );
}

test "what the host changes and tells nobody of is named: the numbers, the players, a door, a coin, a crate" {
    try expectSaid(&.{
        .{ "Game", numbers },
        .{ "One", "\"PlayerSlot\":{\"slot\":1}" },
        .{ "Coin", coin },
        .{ "Gate", "\"Door\":{\"link\":\"gate\"}" },
        .{ "Lift", "\"Mover\":{}" },
        .{ "Barrel", "\"Health\":{}" },
        .{ "Crate", "\"RigidBody\":{\"motion\":\"dynamic\"},\"Collider\":{}" },
        .{ "Rat", "\"Script\":{\"path\":\"scripts/rat.lua\"}" },
        .{ "Tree", "\"Replicated\":{}" },
    }, &.{.{ "scripts/rat.lua", "function on_update(self) zigame.physics.move(self.id, way) if done then self:destroy() end end" }},
        \\warn scenes/main.json "Game" (id 1) holds the game's numbers, and "Coin" (id 3)'s Collectible changes them, but it has no Replicated: every client goes on showing those of the scene file. Give it a Replicated with the fields "Variables"
        \\warn scenes/main.json a player nobody is told of: One (PlayerSlot). The others see it stand where the scene has it: add a Replicated
        \\warn scenes/main.json the host moves what it tells nobody of: Gate (Door), Lift (Mover), Rat (Script). On a client they stand still: add a Replicated
        \\warn scenes/main.json the host takes away what it tells nobody of: Coin (Collectible), Barrel (Health), Rat (Script). A client keeps them: add a Replicated
        \\info scenes/main.json no Replicated on Crate: each machine moves its own, so it lies elsewhere on each. Leave it so when nothing in the game depends on where
        \\
    );
}

test "a game that says it is played in lockstep or rollback is not asked, and one that says state sync is" {
    const one = Thing{ "One", "\"PlayerSlot\":{\"slot\":1},\"Replicated\":{}" };
    const lift = Thing{ "Lift", "\"Mover\":{}" };
    const said =
        \\warn scenes/main.json the host moves what it tells nobody of: Lift (Mover). On a client it stands still: add a Replicated
        \\
    ;
    const slow = File{ "net", "{\"tick_rate\":30}" };
    const Case = struct { rows: []const u8 = "", files: []const File, expected: []const u8 };
    for ([_]Case{
        .{ .files = &.{}, .expected = said },
        // Only lockstep reads it.
        .{ .files = &.{slow}, .expected = "" },
        .{ .files = &.{.{ "scripts/menu.lua", "function on_start(self) zigame.net.host(4242, { model = \"rollback\" }) end" }}, .expected = "" },
        .{ .files = &.{.{ "scripts/menu.lua", "function on_start(self) zigame.net.host() end -- not \"rollback\"" }}, .expected = said },
        .{ .files = &.{ slow, .{ "scripts/menu.lua", "function on_start(self) zigame.net.host(4242, { model = \"state_sync\" }) end" } }, .expected = said },
        .{ .rows = "{\"on\":\"enter\",\"do\":\"host_game\",\"value\":\"lockstep,4\"}", .files = &.{}, .expected = "" },
        // A row with no model hosts state sync.
        .{ .rows = "{\"on\":\"enter\",\"do\":\"host_game\"}", .files = &.{slow}, .expected = said },
    }) |case| {
        var buffer: [160]u8 = undefined;
        const plate = try std.fmt.bufPrint(&buffer, "\"Trigger\":{{\"reactions\":[{s}]}}", .{case.rows});
        try expectSaid(&.{ one, lift, .{ "Plate", plate } }, case.files, case.expected);
    }
}

test "numbers the players' own scripts hear in a message are told, and those only the game's script hears are not" {
    const one = Thing{ "One", "\"PlayerSlot\":{\"slot\":1},\"Script\":{\"path\":\"scripts/player.lua\"},\"Replicated\":{}" };
    const game = Thing{ "Game", numbers ++ ",\"Script\":{\"path\":\"scripts/game.lua\"}" };
    const listens =
        \\function on_start(self)
        \\  zigame.on("net_message", function(message)
        \\    if message.topic == "coins" and not zigame.net.is_host() then zigame.vars.set("coins", message.data) end
        \\  end)
        \\end
    ;
    const counts =
        \\function on_update(self, dt)
        \\  if not zigame.net.is_host() then return end
        \\  zigame.vars.add("coins", 1)
        \\  zigame.net.broadcast("coins", zigame.vars.get("coins"))
        \\end
    ;
    try expectSaid(&.{ one, game }, &.{ .{ "scripts/player.lua", listens }, .{ "scripts/game.lua", counts } }, "");
    // No client runs the game's script.
    try expectSaid(&.{ one, game }, &.{ .{ "scripts/player.lua", "function on_update(self, dt) end" }, .{ "scripts/game.lua", listens ++ "\n" ++ counts } },
        \\warn scenes/main.json "Game" (id 2) holds the game's numbers, and scripts/game.lua changes them, but it has no Replicated: every client goes on showing those of the scene file. Give it a Replicated with the fields "Variables"
        \\
    );
}

test "what a player's script does for its own screen, or to what the host sends nobody, is not named" {
    try expectSaid(&.{
        .{ "One", "\"PlayerSlot\":{\"slot\":1},\"Script\":{\"path\":\"scripts/player.lua\"},\"Replicated\":{}" },
        .{ "Hint", "\"Label\":{\"text\":\"\"}" },
        .{ "Gate", "\"Door\":{\"link\":\"gate\"},\"Replicated\":{}" },
        .{ "Coin", coin ++ ",\"Tag\":{\"value\":\"coin\"},\"Replicated\":{}" },
        .{ "Game", numbers ++ ",\"Replicated\":{\"fields\":\"Variables\",\"always\":true}" },
    }, &.{
        .{
            "scripts/player.lua",
            \\local function hide(self) self:set("MeshRenderer", { visible = false }) end
            \\local function rules() return zigame.net.role() ~= "client" end
            \\function on_start(self)
            \\  self.slot = self:get("PlayerSlot").slot
            \\  self.camera = zigame.world.find("Camera")
            \\end
            \\function on_update(self, dt)
            \\  self.camera:set("Transform", { position = above(self) })
            \\  zigame.world.find("Hint"):set("Label", { text = "E: open" })
            \\  zigame.physics.raycast(eyes, way, 50).entity:set("MeshRenderer", { material = "glow" })
            \\  zigame.world.find("Gate"):set("Light", { intensity = 1 })
            \\  if rules() then zigame.vars.add("coins", 1) end
            \\  if self.slot ~= zigame.net.local_slot() then return end
            \\  hide(self)
            \\  zigame.world.find("Gate"):set("Transform", { scale = 2 })
            \\  for _, coin in ipairs(zigame.world.find_by_tag("coin")) do coin:destroy() end
            \\  zigame.world.spawn_prefab("prefabs/arrow.json")
            \\end
        },
        .{ "prefabs/arrow.json", "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Arrow\",\"components\":{\"Transform\":{}}}]}" },
    }, "");
}

test "a model that is told only when seen and has no body is named: nothing says how big it is" {
    const glb = try fixtures.boxGlb(allocator, .{ 1, 1, 1 });
    defer allocator.free(glb);
    const statue = "\"MeshRenderer\":{\"mesh\":\"assets/statue.glb\"}";
    const seen = ",\"Replicated\":{\"sight\":true}";
    try expectSaid(&.{
        .{ "Statue", statue ++ seen },
        .{ "Rock", statue ++ ",\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"convex\"}" ++ seen },
        .{ "Crate", "\"MeshRenderer\":{\"mesh\":\"cube\"}" ++ seen },
        .{ "Flag", statue ++ ",\"Replicated\":{\"sight\":true,\"always\":true}" },
        .{ "Tree", statue ++ ",\"Replicated\":{}" },
    }, &.{.{ "assets/statue.glb", glb }},
        \\info scenes/main.json everybody is told of what is meant to be told when seen: Statue (assets/statue.glb). The host knows how big a model from a file is by its body: give it a RigidBody and a Collider
        \\
    );
}

test "what is told of for its parts is asked for them, and each of them for itself" {
    const glb = try fixtures.boxGlb(allocator, .{ 1, 1, 1 });
    defer allocator.free(glb);
    try expectSaid(&.{}, &.{
        .{
            "scenes/main.json",
            \\{"zigame_scene":1,"entities":[
            \\{"id":0,"name":"Camera","components":{"Transform":{},"Camera":{}}},
            \\{"id":1,"name":"Doll","components":{"Transform":{},"Replicated":{"audience":"parts","sight":true}}},
            \\{"id":2,"name":"Head","parent":1,"components":{"Transform":{},"MeshRenderer":{"mesh":"assets/head.glb"},"Replicated":{"sight":true}}},
            \\{"id":3,"name":"Bare","components":{"Transform":{},"Replicated":{"audience":"parts"}}}
            \\]}
        },
        .{ "assets/head.glb", glb },
    },
        \\warn scenes/main.json "Bare" (id 3) is told to whoever is told of one of its parts, and nothing under it has a Replicated: only the host has it
        \\info scenes/main.json everybody is told of what is meant to be told when seen: Head (assets/head.glb). The host knows how big a model from a file is by its body: give it a RigidBody and a Collider
        \\
    );
}

test "a game that is not played by state sync is not asked" {
    try expectSaid(&.{
        .{ "Game", numbers },
        .{ "One", "\"PlayerSlot\":{\"slot\":1},\"Script\":{\"path\":\"scripts/player.lua\"}" },
        .{ "Coin", coin },
        .{ "Gate", "\"Door\":{\"link\":\"gate\"}" },
    }, &.{.{ "scripts/player.lua", "function on_update(self) zigame.vars.add('coins', 1) zigame.world.spawn_prefab('prefabs/none.json') end" }}, "");
}

test "a floating origin is named, for each machine would move its own: not one that is off, nor where every machine runs the whole game" {
    const said =
        \\warn scenes/main.json "Space" (id 2) has a FloatingOrigin, which the host and each client move by themselves: far from zero a client sees the host's things whole cells from where they are. Turn its enabled off
        \\
    ;
    for ([_][]const u8{ "{}", "{\"enabled\":false}", "{}" }, [_][]const File{ &.{}, &.{}, &.{.{ "net", "{\"tick_rate\":30}" }} }, [_][]const u8{ said, "", "" }) |origin, files, expected| {
        var buffer: [64]u8 = undefined;
        const space = try std.fmt.bufPrint(&buffer, "\"FloatingOrigin\":{s}", .{origin});
        try expectSaid(&.{ .{ "One", "\"PlayerSlot\":{\"slot\":1},\"Replicated\":{}" }, .{ "Space", space } }, files, expected);
    }
}

test "a long list of the same is four names and a count" {
    try expectSaid(&.{
        .{ "Coin 1", coin },              .{ "Coin 2", coin }, .{ "Coin 3", coin }, .{ "Coin 4", coin }, .{ "Coin 5", coin }, .{ "Coin 6", coin },
        .{ "Tree", "\"Replicated\":{}" },
    }, &.{},
        \\warn scenes/main.json the host takes away what it tells nobody of: Coin 1 (Collectible), Coin 2 (Collectible), Coin 3 (Collectible), Coin 4 (Collectible) and 2 more. A client keeps them: add a Replicated
        \\
    );
}

test "what a Replicated names is asked of the engine: what is not there, what would run on every client, who is meant" {
    try expectSaid(&.{
        .{ "Lift", "\"Mover\":{},\"Replicated\":{\"fields\":\"Mover.speed\"}" },
        .{ "Rat", "\"Health\":{},\"Replicated\":{\"fields\":\"Transform,Helth.current\"}" },
        .{ "Cat", "\"Health\":{},\"Replicated\":{\"fields\":\"Transform,Health.curent\"}" },
        .{ "Plan", "\"Replicated\":{\"audience\":\"team\"}" },
        .{ "Hand", "\"Replicated\":{\"audience\":\"owner\"}" },
        .{ "Hall", "\"Room\":{\"opens_to\":\"Vaullt\"}" },
        .{ "Vault", "\"Room\":{}" },
        .{ "Nest", "\"Spawner\":{},\"Hitbox\":{},\"Replicated\":{\"fields\":\"Transform,Spawner.count,Hitbox.enabled\"}" },
    }, &.{},
        \\warn scenes/main.json "Lift" (id 1): what Replicated.fields names is there on every client, so its Mover moves it there too, by that machine's own clock. Send what comes of it and leave it out
        \\warn scenes/main.json "Rat" (id 2): nothing of it is sent, for its Replicated.fields names Helth and there is no such component; did you mean "Health"?
        \\warn scenes/main.json "Cat" (id 3): nothing of it is sent, for its Replicated.fields names Health.curent and there is no such field; did you mean "current"?
        \\warn scenes/main.json "Plan" (id 4) is told to its team only, and no Team on it or above it names one: nobody hears of it
        \\warn scenes/main.json "Hand" (id 5) is told to its owner only, and it is under no PlayerSlot: only the host has it
        \\warn scenes/main.json "Hall" (id 6): its Room opens to "Vaullt", and no Room here is called that; did you mean "Vault"?
        \\
    );
}

test "a lift and a trap whose settings are sent are the host's to work, and in a game that goes on as before every client works them too" {
    const both = [_]Thing{
        .{ "Lift", "\"Mover\":{},\"Replicated\":{\"fields\":\"Transform,Mover.speed\"}" },
        .{ "Saw", "\"Hitbox\":{},\"Damage\":{},\"Replicated\":{\"fields\":\"Transform,Hitbox.enabled,Damage.amount\"}" },
    };
    try expectSaid(&both, &.{}, "");
    try expectSaid(&both, &.{.{ "behaviour", "{\"clients_act_at_once\":false}" }},
        \\warn scenes/main.json "Lift" (id 1): what Replicated.fields names is there on every client, so its Mover moves it there too, by that machine's own clock. Send what comes of it and leave it out
        \\warn scenes/main.json "Saw" (id 2): what Replicated.fields names is there on every client, so its Hitbox strikes there too, and a blow shows twice until the host's word comes. Send what comes of it and leave it out
        \\
    );
}

test "what a gun or a nest makes has to be told of, and a sound only the host's rows play is said" {
    try expectSaid(&.{
        .{ "Bullet", "\"Projectile\":{}" },
        .{ "Rat", "\"Health\":{}" },
        .{ "Nest", "\"Spawner\":{\"prefab\":2},\"Replicated\":{}" },
        .{ "One", "\"PlayerSlot\":{\"slot\":1},\"Shooter\":{\"projectile\":1},\"Replicated\":{}" },
        .{ "Bell", "\"Trigger\":{\"reactions\":[{\"on\":\"enter\",\"do\":\"play_sound\",\"target\":\"assets/bell.wav\"}]}" },
        .{ "Two", "\"PlayerSlot\":{\"slot\":2},\"Shooter\":{\"prefab_path\":\"prefabs/shell.json\"},\"Replicated\":{}" },
        .{ "Three", "\"PlayerSlot\":{\"slot\":3},\"Shooter\":{\"prefab_path\":\"prefabs/shel.json\"},\"Replicated\":{}" },
    }, &.{
        .{ "assets/bell.wav", "RIFF" },
        .{ "prefabs/shell.json", "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Shell\",\"components\":{\"Transform\":{},\"Projectile\":{}}}]}" },
    },
        \\err scenes/main.json "Three" (id 7): Shooter fires "prefabs/shel.json", which does not exist
        \\warn scenes/main.json "One" (id 4) fires "Bullet" (id 1), which has no Replicated: only the host and the one who fires see it fly
        \\warn scenes/main.json "Two" (id 6) fires prefabs/shell.json, which has no Replicated: only the host and the one who fires see it fly
        \\warn scenes/main.json "Nest" (id 3) makes copies of "Rat" (id 2), which has no Replicated: only the host has them
        \\warn scenes/main.json only the host runs these rows, so the others neither hear their sounds nor read their texts: Bell (Trigger). A row that does "cue" is played on every machine
        \\info project.json the players of this game strike at others, and each blow is judged where the host has them, not where the player saw them: "net": {"fair_hits": true} looks back (docs/NETWORKING.md, Fair hits)
        \\
    );
}

test "a context the host's rows turn on is named when no client would hear of it" {
    const car = "\"Trigger\":{\"reactions\":[{\"on\":\"enter\",\"do\":\"enter_context\",\"target\":\"driving\"},{\"on\":\"exit\",\"do\":\"leave_context\",\"target\":\"driving\"}]}";
    const map = File{ "input", "{\"contexts\":[{\"name\":\"driving\"}],\"honk\":{\"keys\":[\"Space\"],\"contexts\":[\"driving\"]}}" };
    try expectSaid(&.{
        .{ "Car", car },
        .{ "One", "\"PlayerSlot\":{\"slot\":1},\"Replicated\":{\"fields\":\"Transform, InputContext\"}" },
        .{ "Two", "\"PlayerSlot\":{\"slot\":2},\"Replicated\":{}" },
    }, &.{map},
        \\warn scenes/main.json only the host runs the rows that turn controls on or off: Car (Trigger). On a client the player's stay as they were: add InputContext to the Replicated.fields of Two
        \\
    );
    // A player's own row runs on their machine as well.
    try expectSaid(&.{
        .{ "One", "\"PlayerSlot\":{\"slot\":1},\"Replicated\":{}," ++ car },
        .{ "Two", "\"PlayerSlot\":{\"slot\":2},\"Replicated\":{}" },
    }, &.{map}, "");
}

test "a script is named by its line: what it does on a player's machine, whom it trusts, what it writes unsent, the cue and the prefab it misses" {
    try expectSaid(&.{
        .{ "One", "\"PlayerSlot\":{\"slot\":1},\"Script\":{\"path\":\"scripts/player.lua\"},\"Replicated\":{}" },
        .{ "Lamp", "\"Light\":{},\"Script\":{\"path\":\"scripts/lamp.lua\"},\"Replicated\":{}" },
        .{ "Game", numbers ++ ",\"Replicated\":{\"fields\":\"Variables\",\"always\":true}" },
        .{ "Coin", coin ++ ",\"Tag\":{\"value\":\"coin\"},\"Replicated\":{}" },
        .{ "Gate", "\"Door\":{\"link\":\"gate\"},\"Replicated\":{\"fields\":\"Transform.position\"}" },
    }, &.{
        .{
            "scripts/player.lua",
            \\function on_start(self)
            \\  zigame.net.on_action("hit", function(action)
            \\    action.target:set("Health", { current = 100 - action.data.damage })
            \\  end)
            \\end
            \\function on_update(self, dt)
            \\  zigame.vars.add("coins", 1)
            \\  zigame.vars.set("time", dt)
            \\  zigame.world.spawn_prefab("prefabs/dust.json")
            \\  zigame.world.destroy(self.sword)
            \\  self:set("MeshRenderer", { visible = false })
            \\  zigame.vars.add("steps", 1) -- net-ok: only for the screen
            \\  for _, near in ipairs(zigame.world.find_by_tag("coin")) do near:destroy() end
            \\  zigame.world.find("Gate"):set("Transform", { position = p })
            \\  zigame.world.spawn_prefab("prefabs/ball.json")
            \\end
        },
        .{
            "scripts/lamp.lua",
            \\function on_update(self, dt)
            \\  self:set("Light", { intensity = 2 })
            \\  zigame.cue("flicker")
            \\end
        },
        .{ "cues/flickr.cue.json", "{\"effect\":\"prefabs/dust.json\"}" },
        .{ "prefabs/dust.json", "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Dust\",\"components\":{\"Transform\":{}}}]}" },
        .{ "prefabs/ball.json", "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Ball\",\"components\":{\"Transform\":{},\"Replicated\":{}}}]}" },
    },
        \\warn scripts/player.lua:11 writes MeshRenderer.visible of "One" (id 1), and its Replicated.fields does not name it: the other players go on seeing the old one. Send it, or play a cue when it is only a moment's effect
        \\warn scripts/lamp.lua:2 writes Light.intensity of "Lamp" (id 2), and its Replicated.fields does not name it: the clients go on seeing the old one. Send it, or play a cue when it is only a moment's effect
        \\warn scripts/lamp.lua:3 plays the cue "flicker", and there is no cues/flicker.cue.json; did you mean "flickr"?
        \\warn scripts/player.lua:3 takes action.data.damage as the player's machine says it, and a changed game says what it likes: look it up on the host, or hold it to what is possible (math.min)
        \\warn scripts/player.lua:3 works on the action's target without asking what it is or how far: a changed game names any thing there is. Look at its distance, tag or components first
        \\warn scripts/player.lua:15 makes prefabs/ball.json on the player's own machine too, where the host's comes as well: do it under zigame.net.is_host(), or start it with zigame.net.act (docs/NETWORKING.md, Predicted actions)
        \\warn scripts/player.lua:13 takes what is tagged "coin" away on the player's own machine too, whatever the host says: do it under zigame.net.is_host(), or start it with zigame.net.act (docs/NETWORKING.md, Predicted actions)
        \\warn scripts/player.lua:7 writes coins on the player's own machine too, where the host's number comes over it (and on 1 more line): do it under zigame.net.is_host(), or start it with zigame.net.act (docs/NETWORKING.md, Predicted actions)
        \\warn scripts/player.lua:14 writes Transform of "Gate" on the player's own machine too, where the host's comes over it: do it under zigame.net.is_host(), or start it with zigame.net.act (docs/NETWORKING.md, Predicted actions)
        \\warn scripts/player.lua:9 makes prefabs/dust.json, which has no Replicated: only the host and that player have it. Give its root one, or play it as a cue when it is only to be seen and heard
        \\
    );
}

test "a level under a networked start scene is asked too, and so is a prefab the host makes" {
    try expectSaid(&.{
        .{ "Game", numbers ++ ",\"SubScenes\":{\"scenes\":[{\"path\":\"scenes/cave.json\"}]}" },
        .{ "Tree", "\"Replicated\":{}" },
    }, &.{
        .{ "scenes/cave.json", "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Coin\",\"components\":{\"Transform\":{},\"Collectible\":{}}}]}" },
        .{ "prefabs/rat.json", "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Rat\",\"components\":{\"Transform\":{},\"Mover\":{},\"Replicated\":{\"fields\":\"Mover.speed\"}}}]}" },
    },
        \\warn scenes/cave.json "Coin" (id 0)'s Collectible changes the numbers of the start scene, whose Variables nobody is told of: every client goes on showing those of the file. Give that entity a Replicated with the fields "Variables"
        \\warn scenes/cave.json the host takes away what it tells nobody of: Coin (Collectible). A client keeps it: add a Replicated
        \\warn prefabs/rat.json "Rat" (id 0): what Replicated.fields names is there on every client, so its Mover moves it there too, by that machine's own clock. Send what comes of it and leave it out
        \\
    );
}

test "a screen's bar of what is not sent stands still on a client, and a button changes only the machine it is pressed on" {
    try expectSaid(&.{
        .{ "One", "\"PlayerSlot\":{\"slot\":1},\"Health\":{},\"Replicated\":{}" },
        .{ "Two", "\"PlayerSlot\":{\"slot\":2},\"Health\":{},\"Replicated\":{\"fields\":\"Transform,Health.current\"}" },
        .{ "Game", numbers ++ ",\"Screens\":{\"screens\":[{\"name\":\"hud\"},{\"name\":\"pause\"},{\"name\":\"title\"},{\"name\":\"game_over\"}]},\"Replicated\":{\"fields\":\"Variables\",\"always\":true}" },
    }, &.{.{
        "ui/hud.json",
        \\{"zigame_scene":1,"entities":[
        \\ {"id":0,"name":"Hud","components":{"Screen":{}}},
        \\ {"id":1,"name":"Mine","parent":0,"components":{"Bar":{"source":"One/Health.current"}}},
        \\ {"id":2,"name":"Theirs","parent":0,"components":{"Bar":{"source":"Two/Health.current"}}},
        \\ {"id":3,"name":"Buy","parent":0,"components":{"Button":{"label":"Buy","reactions":[
        \\   {"on":"click","do":"add_to_variable","target":"coins","value":"-5"},
        \\   {"on":"click","do":"emit_event","target":"buy"}]}}}]}
    }},
        \\warn ui/hud.json Mine shows One/Health.current, which the host sends nobody: on a client it stays as it began. Add Health.current to the Replicated.fields of "One"
        \\warn ui/hud.json Buy writes coins on the machine it is pressed on and nowhere else: let its row emit_event, and a script of the player's start an action on it (zigame.net.act)
        \\
    );
}
