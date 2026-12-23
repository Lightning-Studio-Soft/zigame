//! `zigame.save.on_load` in a real game (`scripting/save_loaded.zig`): a game
//! that has changed since brings its own part of a player's save forward.
const std = @import("std");
const ops_mod = @import("ops.zig");
const save = @import("../save/save.zig");
const components = @import("../components/mod.zig");
const scene_ops = @import("scene_ops.zig");
const agent_files = @import("../project/agent_files.zig");
const manifest_mod = @import("../project/manifest.zig");
const tree = @import("../package/tree.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const Dir = std.Io.Dir;
const Session = ops_mod.Session;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A game in a folder of its own: `scenes/main.json` with the hero and
/// `scenes/title.json` with nothing in it.
pub const Game = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root: []const u8,
    session: *Session,

    const main_scene =
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 0, "name": "Rules", "components": { "Variables": { "vars": [
        \\    { "name": "coins", "number": 0 }, { "name": "hero", "kind": "text", "text": "Ada" }, { "name": "lamp", "kind": "flag", "flag": true } ] } } },
        \\  { "id": 1, "name": "Hero", "components": { "Transform": {}, "Persist": { "key": "hero" }, "Script": { "path": "scripts/hero.lua" } } },
        \\  { "id": 2, "name": "Chest", "parent": 1, "components": { "Transform": {}, "Persist": {} } }
        \\] }
    ;

    pub fn start(hero: []const u8, scene: []const u8) !Game {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena.deinit();
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const root = try std.fs.path.join(arena.allocator(), &.{ buffer[0..try tmp.dir.realPath(io, &buffer)], "game" });
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Game", .{});
        project.deinit();
        var self: Game = .{ .arena = arena, .tmp = tmp, .root = root, .session = undefined };
        try self.write("scenes/main.json", main_scene);
        try self.write("scenes/title.json", "{ \"zigame_scene\": 1, \"entities\": [] }");
        try self.write("scripts/hero.lua", hero);
        self.session = try Session.open(allocator, io, root);
        errdefer self.session.deinit();
        try self.play(scene);
        return self;
    }

    /// A copy of the small game `files/<path>` of the museum, stopped.
    fn kept(path: []const u8) !Game {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena.deinit();
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const root = try std.fs.path.join(arena.allocator(), &.{ buffer[0..try tmp.dir.realPath(io, &buffer)], "game" });
        const museum = std.fs.path.dirname(@import("museum_paths").games_file).?;
        _ = try tree.copyDir(allocator, io, try std.fs.path.join(arena.allocator(), &.{ museum, "files", path }), root);
        return .{ .arena = arena, .tmp = tmp, .root = root, .session = try Session.open(allocator, io, root) };
    }

    pub fn deinit(self: *Game) void {
        self.session.deinit();
        self.tmp.cleanup();
        self.arena.deinit();
    }

    pub fn write(self: *Game, path: []const u8, text: []const u8) !void {
        const full = try std.fs.path.join(self.arena.allocator(), &.{ self.root, path });
        try Dir.cwd().createDirPath(io, std.fs.path.dirname(full).?);
        try Dir.cwd().writeFile(io, .{ .sub_path = full, .data = text });
    }

    /// The game started again at `scene`, two frames in.
    pub fn play(self: *Game, scene: []const u8) !void {
        if (self.session.play_state != .stopped) try self.session.ops().setPlayState(.stopped);
        try self.session.ops().loadScene(scene);
        try self.session.ops().setPlayState(.playing);
        self.frames(2);
    }

    pub fn frames(self: *Game, count: u32) void {
        for (0..count) |_| _ = self.session.advance(1.0 / 60.0);
    }

    /// The hero's `self.state` as a save has it.
    fn state(self: *Game) ![]const u8 {
        const arena = self.arena.allocator();
        const text = try @import("save_ops.zig").saveText(self.session);
        defer self.session.allocator.free(text);
        const document = try save.parse(arena, text);
        const states = document.object.get("script_states") orelse return "";
        var iterator = states.object.iterator();
        const only = iterator.next().?;
        try expect(iterator.next() == null);
        return std.json.Stringify.valueAlloc(arena, only.value_ptr.*, .{});
    }

    fn variable(self: *Game, name: []const u8) []const u8 {
        const row = components.variables_mod.tableConst(&self.session.world).?.get(name) orelse return "(none)";
        return row.getText();
    }

    pub fn noErrors(self: *Game) !void {
        for (self.session.script_errors.items) |failure| std.debug.print("{s}: {s}\n", .{ failure.path, failure.message });
        try expectEqual(@as(usize, 0), self.session.script_errors.items.len);
    }
};

/// The first version of the game: seven coins.
const first_version =
    \\function on_update(self, dt)
    \\  self.state.coins = 7
    \\end
;

test "save on_load: a script brings its own data forward before its next update, and only from a save that needs it" {
    var game = try Game.start(first_version, "scenes/main.json");
    defer game.deinit();
    try game.session.project.setManifestKey(allocator, "version", "\"1\"");
    try game.session.ops().saveGame(.{ .slot = "one" });
    try expectEqualStrings("{\"coins\":7}", try game.state());

    // The game's second version calls them gold, and its update needs them.
    try game.session.project.setManifestKey(allocator, "version", "\"2\"");
    try game.write("scripts/hero.lua",
        \\function on_start(self)
        \\  self.state.gold = 0
        \\  zigame.save.on_load(function(saved)
        \\    self.state.told = (self.state.told or 0) + 1
        \\    self.state.from = saved.version
        \\    if saved.version == "1" then
        \\      self.state.gold = self.state.coins
        \\      self.state.coins = nil
        \\    end
        \\  end)
        \\end
        \\function on_update(self, dt)
        \\  self.state.next = self.state.gold + 1
        \\end
    );
    try game.play("scenes/main.json");
    try game.session.ops().loadGame("one");
    try expectEqualStrings("{\"from\":\"1\",\"gold\":7,\"told\":1}", try game.state());
    game.frames(3);
    try game.noErrors();
    try expectEqualStrings("{\"from\":\"1\",\"gold\":7,\"next\":8,\"told\":1}", try game.state());

    // A save of this version is told as well, and has nothing to bring forward.
    try game.session.ops().saveGame(.{ .slot = "two" });
    try game.session.ops().loadGame("two");
    game.frames(1);
    try game.noErrors();
    try expectEqualStrings("{\"from\":\"2\",\"gold\":7,\"next\":8,\"told\":2}", try game.state());
}

test "save on_load: the docs' own example brings a save that zigame 1.0.0 wrote forward, and leaves later saves alone" {
    const section = agent_files.scripting_reference[std.mem.indexOf(u8, agent_files.scripting_reference, "\n### A save from an older version of the game\n").?..];
    const opening = "\n```lua\n";
    const start = std.mem.indexOf(u8, section, opening).? + opening.len;
    const example = section[start..std.mem.indexOfPos(u8, section, start, "\n```").?];

    // The game's next version, which counts its gold on: finished on 1.0.0 or
    // on this zigame, and whether or not it says a version of its own.
    for ([_][]const u8{ "\"1.0.0\"", "\"" ++ manifest_mod.engine_version ++ "\"" }) |engine| for ([_]?[]const u8{ "\"2\"", null }) |version| {
        var game = try Game.kept("1.0.0/coins");
        defer game.deinit();
        try game.session.project.setManifestKey(allocator, "engine", engine);
        try game.session.project.setManifestKey(allocator, "version", version);
        try game.write("scripts/hero.lua", try std.mem.concat(game.arena.allocator(), u8, &.{ example, "\nfunction on_update(self, dt) self.state.gold = self.state.gold + 1 end\n" }));
        try game.play("scenes/main.json");
        try game.session.ops().loadGame("one");
        try expectEqualStrings("{\"gold\":7}", try game.state());
        game.frames(2);
        try game.noErrors();

        try game.session.ops().saveGame(.{ .slot = "two" });
        game.frames(3);
        try expectEqualStrings("{\"gold\":12}", try game.state());
        try game.session.ops().loadGame("two");
        try expectEqualStrings("{\"gold\":9}", try game.state());
        try game.noErrors();
    };
}

test "save on_load: a script that comes with the save hears of it after its on_start, whatever the save holds of scripts" {
    // No script keeps a state, so the save has none to give back: what
    // happens is written in a game variable.
    var game = try Game.start(
        \\local function note(what) zigame.vars.set("hero", zigame.vars.get("hero") .. " " .. what) end
        \\function on_start(self)
        \\  zigame.save.on_load(function(saved) note(saved.scene) end)
        \\  note("starts")
        \\end
        \\function on_update(self, dt)
        \\  if not self.updated then note("updates") end
        \\  self.updated = true
        \\end
    , "scenes/main.json");
    defer game.deinit();
    _ = components.variables_mod.setText(&game.session.world, "hero", "Ada");
    try game.session.ops().saveGame(.{ .slot = "one" });
    try expectEqualStrings("", try game.state());

    // From the title, the hero and its script come with the load.
    try game.play("scenes/title.json");
    const scripts = game.session.scripts.?;
    try expectEqual(@as(usize, 0), scripts.instanceCount());
    try game.session.ops().loadGame("one");
    try expect(scripts.loaded != null);
    game.frames(1);
    try game.noErrors();
    try expectEqualStrings("Ada starts scenes/main.json updates", game.variable("hero"));
    // Nothing is kept once everybody has heard, and nobody hears twice.
    try expect(scripts.loaded == null);
    game.frames(2);
    try expectEqualStrings("Ada starts scenes/main.json updates", game.variable("hero"));
}

test "save on_load: what the save said, by today's ids" {
    var game = try Game.start(
        \\function on_start(self)
        \\  self.state.bag = { "rope" }
        \\  zigame.save.on_load(function(saved)
        \\    local out = { saved.engine, tostring(saved.version), saved.scene, #saved.entities }
        \\    for _, name in ipairs({ "coins", "hero", "lamp", "gone" }) do out[#out + 1] = tostring(saved.variables[name]) end
        \\    for _, row in ipairs(saved.entities) do
        \\      out[#out + 1] = row.name .. "#" .. row.id .. "<" .. tostring(row.parent) .. " " .. row.key
        \\      out[#out + 1] = tostring(row.components.Persist.active) .. tostring(row.state and row.state.bag[1])
        \\    end
        \\    self.state.said = table.concat(out, " ")
        \\  end)
        \\end
    , "scenes/main.json");
    defer game.deinit();
    try game.session.ops().saveGame(.{ .slot = "one" });
    // The hero is another entity by now; its key tells it is the same.
    const world = &game.session.world;
    const hero = world.getComponent(1, components.Persist).?.*;
    _ = world.destroyEntity(1);
    try world.createEntityWithId(30);
    try world.setName(30, "Hero");
    try world.setComponent(30, components.Persist, hero);
    var script: components.ScriptComponent = .{};
    script.setPath("scripts/hero.lua");
    try world.setComponent(30, components.ScriptComponent, script);
    game.frames(1);
    try game.session.ops().loadGame("one");
    try game.noErrors();
    const wanted = try std.fmt.allocPrint(game.arena.allocator(), "{{\"bag\":[\"rope\"],\"said\":\"{s} nil scenes/main.json 2 0 Ada true nil Hero#30<nil hero truerope Chest#2<30  truenil\"}}", .{@import("../version.zig").engine});
    try expectEqualStrings(wanted, try game.state());
}

test "save: a variable the game has gained since starts as its scene says, whatever was played before the load" {
    // From before the game had a hero's name and a lamp.
    const old_save =
        \\{ "zigame_save": 1, "scene": "scenes/main.json", "variables": { "vars": [ { "name": "coins", "number": 7 } ] }, "entities": [] }
    ;
    // The scene is once the base, and once a level under one without variables.
    for ([_]bool{ false, true }) |level| {
        var game = try Game.start("", "scenes/main.json");
        defer game.deinit();
        try game.write("saves/old.json", if (level)
            try std.mem.replaceOwned(u8, game.arena.allocator(), old_save, "scenes/main.json", "scenes/title.json")
        else
            old_save);
        const world = &game.session.world;
        const variables = components.variables_mod;
        for ([_]bool{ false, true }) |played| {
            try game.play(if (level) "scenes/title.json" else "scenes/main.json");
            if (level) {
                _ = try scene_ops.loadAdditive(game.session, "scenes/main.json");
                game.frames(1);
            }
            if (played) {
                _ = variables.setNumber(world, "coins", 99);
                _ = variables.setText(world, "hero", "Bo");
                _ = variables.setFlag(world, "lamp", false);
                variables.table(world).?.declare("made_while_it_played").?.number = 3;
            }
            // Twice: what the first load left is what was played before the second.
            for (0..2) |_| {
                try game.session.ops().loadGame("old");
                const table = variables.tableConst(world).?;
                try expectEqual(@as(usize, 3), table.all().len);
                try expectEqual(@as(f64, 7), table.get("coins").?.number);
                try expectEqualStrings("Ada", game.variable("hero"));
                try expect(table.get("lamp").?.flag);
                _ = variables.setText(world, "hero", "Cy");
            }
        }
        // Another level's table is another start, also when it takes the same ids.
        if (level) {
            try scene_ops.unload(game.session, "scenes/main.json");
            try game.write("scenes/second.json",
                \\{ "zigame_scene": 1, "entities": [ { "id": 0, "name": "Rules", "components": { "Variables": { "vars": [ { "name": "hero", "kind": "text", "text": "Dee" } ] } } } ] }
            );
            _ = try scene_ops.loadAdditive(game.session, "scenes/second.json");
            _ = variables.setText(world, "hero", "Bo");
            try game.session.ops().loadGame("old");
            try expectEqualStrings("Dee", game.variable("hero"));
        }
    }
}

test "the list of saves gives back all it took, also for a save that says the game's version" {
    var game = try Game.start(first_version, "scenes/main.json");
    defer game.deinit();
    try game.session.project.setManifestKey(allocator, "version", "\"1.2\"");
    try game.session.ops().saveGame(.{ .slot = "one" });
    // The test's allocator says what nobody gave back.
    const saves = try game.session.ops().listSaves(allocator);
    defer Session.freeSaveList(allocator, saves);
    try expectEqual(@as(usize, 1), saves.len);
    try expectEqualStrings("scenes/main.json", saves[0].scene);
}

test "save on_load: a cancelled listener and a game that never asked hear nothing" {
    var game = try Game.start(
        \\function on_start(self)
        \\  local heard = zigame.save.on_load(function() error("cancelled") end)
        \\  heard:cancel()
        \\end
    , "scenes/main.json");
    defer game.deinit();
    try game.session.ops().saveGame(.{ .slot = "one" });
    try game.session.ops().loadGame("one");
    // The table is made for a listener, and there was none.
    try expectEqual(@import("zlua").no_ref, game.session.scripts.?.loaded.?.table_ref);
    game.frames(1);
    try game.noErrors();

    // One that fails is its script's error, like any other.
    try game.write("scripts/hero.lua", "function on_start(self) zigame.save.on_load(function(saved) error(\"no \" .. saved.scene) end) end");
    try game.play("scenes/main.json");
    try game.session.ops().loadGame("one");
    game.frames(1);
    try expectEqual(@as(usize, 1), game.session.script_errors.items.len);
    try expect(std.mem.indexOf(u8, game.session.script_errors.items[0].message, "no scenes/main.json") != null);
}
