//! **Every plain-file edit of the project's own settings applies live**
//! (docs/PROJECT_FORMAT.md → "Hot reload").
//!
//! A project is plain files a person, an agent, a text editor or a script may
//! change, and the editor and a running game follow. Until 2026-10-13 the
//! watcher scanned only the subfolders, so these did nothing until the project
//! was opened again: `project.json` (the theme, its fonts, the input map, the
//! physics, audio, perf settings…), `strings.json`, and the screens under
//! `ui/`. Run 3 of the dogfood game (docs/GAME_QUALITY.md) wrote its theme
//! into `project.json` by hand and had to say "button labels will switch to
//! the game's font the next time the project is opened".
//!
//! Every test here writes the file the way an outsider does — a plain write
//! of the bytes, never the op — runs the watcher's two scans and one `pump`,
//! and reads the live state. Written before the fix: each claim below failed
//! for the reason its name gives.
const std = @import("std");
const test_project = @import("../project/test_project.zig");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const ui = @import("../ui/mod.zig");
const project_fonts = @import("../project/fonts.zig");
const physics_mod = @import("../physics/physics.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The top-down template (it lists four screens: title, hud, pause,
/// game_over), opened as the editor opens it, without git.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    nodes: std.ArrayList(ui.layout.Node) = .empty,

    fn init() !Fixture {
        return initWith(.{});
    }

    fn initWith(options: struct { git: bool = false }) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        if (options.git) {
            try test_project.createWithGit(root, "top_down_2d", "Reload");
        } else {
            var project = try Project.createWithOptions(allocator, root, "top_down_2d", "Reload", .{ .git = false });
            project.deinit();
        }
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.nodes.deinit(allocator);
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    /// Write a project file as a text editor or a terminal agent does: the
    /// bytes, straight onto the disk.
    fn write(self: *Fixture, rel: []const u8, data: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ self.root, rel });
        defer allocator.free(path);
        if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(std.testing.io, parent);
        // Whole, as an editor saves: staged at the root (not watched) and
        // renamed over the file. A plain write is a truncate then a write, and
        // the watcher thread caught the half-file on a loaded machine, counting
        // `manifest_failures` 4 where the test made 3 (2026-11-11).
        const staged = try std.fs.path.join(allocator, &.{ self.root, ".zigame-test-save" });
        defer allocator.free(staged);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = staged, .data = data });
        try std.Io.Dir.cwd().rename(staged, std.Io.Dir.cwd(), path, std.testing.io);
    }

    fn read(self: *Fixture, rel: []const u8) ![]u8 {
        return self.session.project.readFile(allocator, rel, 1 << 20);
    }

    /// `project.json` with one top-level key replaced by `value_json`, written
    /// back by hand (indented, as a person's editor would keep it).
    fn setManifestKeyByHand(self: *Fixture, key: []const u8, value_json: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        const bytes = try self.session.project.readFile(scratch, "project.json", 1 << 20);
        var parsed = try std.json.parseFromSliceLeaky(std.json.Value, scratch, bytes, .{});
        const value = try std.json.parseFromSliceLeaky(std.json.Value, scratch, value_json, .{});
        try parsed.object.put(scratch, key, value);
        var out: std.Io.Writer.Allocating = .init(scratch);
        try std.json.Stringify.value(parsed, .{ .whitespace = .indent_2 }, &out.writer);
        try out.writer.writeByte('\n');
        try self.write("project.json", out.written());
    }

    /// Two watcher scans (seen, then stable) and the frame's `pump`: what
    /// every host does between a save landing and the next frame.
    fn sync(self: *Fixture) void {
        const watcher = self.session.watcher.?;
        watcher.scanOnce();
        watcher.scanOnce();
        _ = self.session.pump();
    }

    /// The widget called `name` as this frame lays it out, at 1280x720.
    fn node(self: *Fixture, name: []const u8) !ui.layout.Node {
        self.session.resolveBindings();
        self.nodes.clearRetainingCapacity();
        try self.session.presentationNodes(1280, 720, &self.nodes);
        for (self.nodes.items) |item| {
            if (std.mem.eql(u8, item.name, name)) return item;
        }
        return error.NoSuchWidget;
    }

    /// The entity carrying the scene's `Screens` list.
    fn holderOf(self: *Fixture) !Entity {
        var iter = self.session.world.entityIterator();
        while (iter.next()) |entity| {
            if (self.session.world.hasComponent(entity, components.Screens)) return entity;
        }
        return error.NoScreensList;
    }
};

test "a theme written into project.json by hand restyles the shown screen: its colours and its font" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.ops().showScreen(.{ .name = "title" });
    try expectEqualStrings("sans", (try fixture.node("PlayButton")).font);

    try fixture.setManifestKeyByHand("theme", "{\"font\":\"mono\",\"accent\":\"#ff0000\",\"radius\":2}");
    fixture.sync();

    try expectEqualStrings("mono", fixture.session.theme.getFont());
    try expectEqual(@as(f32, 1), fixture.session.theme.accent[0]);
    try expectEqual(@as(f32, 0), fixture.session.theme.accent[1]);
    try expectEqual(@as(f32, 2), fixture.session.theme.radius);
    // What the painter is handed this frame: the button's face is the theme's.
    try expectEqualStrings("mono", (try fixture.node("PlayButton")).font);
    // The screen stayed up through it.
    try expect(fixture.session.screens.isShown("title"));
}

test "a game whose project.json says 1.0 goes on drawing as 1.0 did, through every new theme" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try expect(fixture.session.theme.draws_as_written);
    try fixture.setManifestKeyByHand("theme",
        \\{"styles":{"a":{"size":1},"b":{"size":2},"c":{"size":3},"d":{"size":4},"e":{"size":5},"f":{"size":6},"g":{"size":7},"h":{"size":8},"i":{"size":9},"j":{"size":10}}}
    );
    fixture.sync();
    try expect(fixture.session.theme.style("j") != null);
    // Another version alone, and the theme is read anew by it.
    try fixture.setManifestKeyByHand("engine", "\"1.0.0\"");
    fixture.sync();
    try expect(!fixture.session.theme.draws_as_written);
    try expect(fixture.session.theme.style("i") != null and fixture.session.theme.style("j") == null);
    try fixture.setManifestKeyByHand("theme", "{\"radius\":2}");
    fixture.sync();
    try expectEqual(@as(f32, 2), fixture.session.theme.radius);
    try expect(!fixture.session.theme.draws_as_written);
    try fixture.ops().setTheme(.{ .json = "{\"radius\":3}" });
    try expectEqual(@as(f32, 3), fixture.session.theme.radius);
    try expect(!fixture.session.theme.draws_as_written);
    // A preset is a theme from the start, and still this game's.
    try fixture.ops().setTheme(.{ .preset = "clean" });
    try expect(!fixture.session.theme.draws_as_written);
    // Opened again, it is the same game.
    const reopened = try Session.open(allocator, std.testing.io, fixture.root);
    defer reopened.deinit();
    try expect(!reopened.theme.draws_as_written);
}

test "a font added to project.json by hand is registered, and the theme may name it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.ops().showScreen(.{ .name = "title" });
    // The registry holds bytes; nothing reads them as a font in this tier.
    try fixture.write("assets/fonts/hand.ttf", "stand-in bytes for a TTF");
    try expect(project_fonts.get("Hand") == null);

    try fixture.setManifestKeyByHand("fonts", "{\"Hand\":\"assets/fonts/hand.ttf\"}");
    try fixture.setManifestKeyByHand("theme", "{\"font\":\"Hand\"}");
    fixture.sync();

    try expectEqualStrings("stand-in bytes for a TTF", project_fonts.get("Hand") orelse return error.FontNotRegistered);
    try expectEqualStrings("Hand", (try fixture.node("PlayButton")).font);
}

test "a font whose file arrives after project.json named it is registered, and a font file replaced is read again" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // A `git pull`, or an agent that writes the settings first: the name
    // comes before the file.
    try fixture.setManifestKeyByHand("fonts", "{\"Hand\":\"assets/fonts/hand.ttf\"}");
    fixture.sync();
    try expect(project_fonts.get("Hand") == null);

    try fixture.write("assets/fonts/hand.ttf", "stand-in bytes for a TTF");
    fixture.sync();
    try expectEqualStrings("stand-in bytes for a TTF", project_fonts.get("Hand") orelse return error.FontNotRegistered);

    // A better cut of the same font, saved over it.
    try fixture.write("assets/fonts/hand.ttf", "stand-in bytes for the next cut of it");
    fixture.sync();
    try expectEqualStrings("stand-in bytes for the next cut of it", project_fonts.get("Hand").?);

    // A second session beside this one (a lane's view, a replay) brings what
    // is missing and leaves the faces the window draws with alone.
    const lane = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(fixture.root).?, "lane" });
    defer allocator.free(lane);
    var project = try Project.createWithOptions(allocator, lane, "top_down_2d", "Lane", .{ .git = false });
    defer project.deinit();
    try project.writeFile("assets/fonts/hand.ttf", "the lane's own cut");
    try project.writeFile("assets/fonts/new.ttf", "a font only the lane has");
    try project.setFont(allocator, "Hand", "assets/fonts/hand.ttf");
    try project.setFont(allocator, "New", "assets/fonts/new.ttf");
    const beside = try Session.openWith(allocator, std.testing.io, lane, .{ .fonts = .add, .watch = false });
    defer beside.deinit();
    try expectEqualStrings("a font only the lane has", project_fonts.get("New") orelse return error.FontNotRegistered);
    beside.onAssetChanged("assets/fonts/hand.ttf", .modified);
    try expectEqualStrings("stand-in bytes for the next cut of it", project_fonts.get("Hand").?);
}

test "an action rebound in project.json by hand is the one the game reads" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.setManifestKeyByHand("input", "{\"jump\":{\"keys\":[\"J\"],\"buttons\":[\"north\"]}}");
    fixture.sync();

    const jump = fixture.session.input_map.find("jump") orelse return error.ActionMissing;
    var names: [8][]const u8 = undefined;
    const pressed_by = fixture.session.input_map.pressNames("jump", &names);
    var has_j = false;
    for (pressed_by) |name| {
        if (std.mem.eql(u8, name, "J")) has_j = true;
    }
    try expect(has_j);
    _ = jump;
    // Pressing it the way an agent's playtest does reaches the action.
    try fixture.ops().setPlayState(.playing);
    try fixture.ops().injectInput(.{ .kind = .key, .name = "J", .phase = .press, .frames = 2 });
    try fixture.ops().step(1);
    const snapshot = fixture.session.scriptInput() orelse return error.NoScripts;
    try expect(fixture.session.input_map.down(snapshot, "jump"));
}

test "what somebody wrote into an action by hand and zigame does not know stays when the map is written" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.setManifestKeyByHand("input",
        \\{"jump":{"keys":["J"],"later":{"steps":[1,2.5],"note":"mine"},"seconds":0.4,"trigger":"hold"},"fire":{"keys":["F"],"later":true}}
    );
    fixture.sync();
    // Another action rebound, the same one, and one of its own fields taken back.
    try fixture.ops().setInputMap(.{ .action = "fire", .keys = &.{"G"} });
    try fixture.ops().setInputMap(.{ .action = "jump", .keys = &.{"K"}, .extras = .{ .trigger = .press } });
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const document = try std.json.parseFromSliceLeaky(std.json.Value, arena, fixture.session.project.manifest_text, .{});
    const actions = document.object.get("input").?.object;
    const jump = actions.get("jump").?.object;
    try expectEqualStrings("{\"steps\":[1,2.5],\"note\":\"mine\"}", try std.json.Stringify.valueAlloc(arena, jump.get("later").?, .{}));
    try expectEqualStrings("[\"K\"]", try std.json.Stringify.valueAlloc(arena, jump.get("keys").?, .{}));
    try expect(jump.get("trigger") == null);
    try expect(actions.get("fire").?.object.get("later").?.bool);
    // An action that is removed takes it along.
    try fixture.ops().setInputMap(.{ .action = "fire", .remove = true });
    try expect(std.mem.indexOf(u8, fixture.session.project.manifest_text, "\"later\": true") == null);
}

test "a line changed in strings.json by hand re-resolves every @key, on a shown screen, while stopped" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write("ui/menu.json",
        \\{"zigame_scene":1,"entities":[
        \\ {"id":0,"name":"Root","parent":null,"components":{"Screen":{"name":"menu"}}},
        \\ {"id":1,"name":"Start","parent":0,"components":{"Button":{"label":"@start","anchor":"center","pivot":"center"}}}
        \\]}
    );
    try fixture.ops().setComponent(.{ .entity = try fixture.holderOf(), .component = "Screens", .fields_json =
        \\{"screens":[{"name":"menu","path":"ui/menu.json","show_on_start":false}]}
    });
    try fixture.ops().showScreen(.{ .name = "menu" });

    try fixture.write("strings.json", "{\"start\":\"Begin\"}\n");
    fixture.sync();
    try expectEqualStrings("Begin", (try fixture.node("Start")).text);

    try fixture.write("strings.json", "{\"start\":\"Go on, then\"}\n");
    fixture.sync();
    try expectEqualStrings("Go on, then", (try fixture.node("Start")).text);
    try expectEqualStrings("Go on, then", fixture.session.strings.lookup("start").?);
}

test "a shown screen rebuilds from its file edited by hand and stays shown; one not shown picks it up when shown" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.ops().showScreen(.{ .name = "title" });
    try expectEqualStrings("Play", (try fixture.node("PlayButton")).text);

    const title = try fixture.read("ui/title.json");
    defer allocator.free(title);
    const edited = try std.mem.replaceOwned(u8, allocator, title, "\"label\": \"Play\"", "\"label\": \"Start the run\"");
    defer allocator.free(edited);
    try expect(!std.mem.eql(u8, title, edited));
    try fixture.write("ui/title.json", edited);

    const pause = try fixture.read("ui/pause.json");
    defer allocator.free(pause);
    const pause_edited = try std.mem.replaceOwned(u8, allocator, pause, "\"name\": \"pause\"", "\"name\": \"pause\", \"dim\": 0.25");
    defer allocator.free(pause_edited);
    try fixture.write("ui/pause.json", pause_edited);
    fixture.sync();

    try expect(fixture.session.screens.isShown("title"));
    try expect(!fixture.session.screens.isShown("pause"));
    try expectEqualStrings("Start the run", (try fixture.node("PlayButton")).text);
}

test "physics settings edited by hand apply at once while stopped, and wait for Stop while playing" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const before = fixture.session.physics.?.engine();
    const other: []const u8 = if (before == .three_d) "\"2d\"" else "\"3d\"";
    const other_engine: physics_mod.Engine = if (before == .three_d) .two_d else .three_d;

    try fixture.setManifestKeyByHand("physics", other);
    fixture.sync();
    try expectEqual(other_engine, fixture.session.physics.?.engine());
    try expect(fixture.session.scripts.?.physics == fixture.session.physics);

    try fixture.ops().setPlayState(.playing);
    try fixture.ops().step(2);
    try fixture.setManifestKeyByHand("physics", if (before == .three_d) "\"3d\"" else "\"2d\"");
    fixture.sync();
    // The running game keeps the simulation it started with…
    try expectEqual(other_engine, fixture.session.physics.?.engine());
    // …and Stop brings in the one the file asks for.
    try fixture.ops().setPlayState(.stopped);
    try expectEqual(before, fixture.session.physics.?.engine());
}

test "audio buses and the frame budget edited by hand reach the mixer and the perf line" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.setManifestKeyByHand("audio", "{\"buses\":{\"ambience\":0.25}}");
    try fixture.setManifestKeyByHand("perf", "{\"budget_ms\":8}");
    fixture.sync();
    try expectEqual(@as(?f32, 0.25), fixture.session.audio.?.busVolume("ambience"));
    try expectEqual(@as(f64, 8), fixture.session.perf.budget_ms);
    // Effects follow it: a quarter of the frame, until the file says more.
    try expectEqual(@as(f32, 2), fixture.session.effects.budget_ms);
    try fixture.setManifestKeyByHand("perf", "{\"budget_ms\":8,\"effects_ms\":5}");
    fixture.sync();
    try expectEqual(@as(f32, 5), fixture.session.effects.budget_ms);
}

test "a broken project.json changes nothing and is one error line that names its line" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.setManifestKeyByHand("theme", "{\"font\":\"mono\"}");
    fixture.sync();
    try expectEqual(@as(u32, 1), fixture.session.hot_reload.manifest_reloads);
    const adopted = try allocator.dupe(u8, fixture.session.project.manifest_text);
    defer allocator.free(adopted);

    // Not JSON: a trailing comma on line 3. Its theme must not apply.
    try fixture.write("project.json",
        \\{
        \\  "name": "Reload",
        \\  "theme": { "font": "sans", },
        \\  "default_scene": "scenes/main.json"
        \\}
        \\
    );
    fixture.sync();
    try expectEqual(@as(u32, 1), fixture.session.hot_reload.manifest_failures);
    try expect(std.mem.startsWith(u8, fixture.session.hot_reload.lastProblem(), "project.json:3: error: "));
    try expectEqualStrings("mono", fixture.session.theme.getFont());
    try expectEqualStrings(adopted, fixture.session.project.manifest_text);

    // Valid JSON the manifest refuses (a frame budget of 0 ms), with a theme
    // change beside it: still nothing at all is applied.
    try fixture.write("project.json",
        \\{
        \\  "name": "Reload",
        \\  "theme": { "font": "sans" },
        \\  "perf": { "budget_ms": 0 }
        \\}
        \\
    );
    fixture.sync();
    try expectEqual(@as(u32, 2), fixture.session.hot_reload.manifest_failures);
    try expect(std.mem.startsWith(u8, fixture.session.hot_reload.lastProblem(), "project.json:4: error: perf"));
    try expectEqualStrings("mono", fixture.session.theme.getFont());

    // A value only the session's own reader refuses (the input map is not an
    // object): one line on its key's line, nothing applied.
    try fixture.write("project.json",
        \\{
        \\  "name": "Reload",
        \\  "theme": { "font": "sans" },
        \\  "input": 5
        \\}
        \\
    );
    fixture.sync();
    try expectEqual(@as(u32, 3), fixture.session.hot_reload.manifest_failures);
    try expect(std.mem.startsWith(u8, fixture.session.hot_reload.lastProblem(), "project.json:4: error: input"));
    try expectEqualStrings("mono", fixture.session.theme.getFont());

    // Fixed, it applies.
    try fixture.write("project.json", "{\"name\":\"Reload\",\"theme\":{\"font\":\"sans\"}}\n");
    fixture.sync();
    try expectEqual(@as(u32, 2), fixture.session.hot_reload.manifest_reloads);
    try expectEqualStrings("sans", fixture.session.theme.getFont());
}

test "scene guard: set_string never writes over a strings.json that does not load" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const broken = "{\"play\":\"Play\",\"quit\":\"Quit\",,}";
    try fixture.write("strings.json", broken);
    try std.testing.expectError(error.InvalidJson, fixture.ops().setString(.{ .key = "back", .value = "Back" }));
    const held = try fixture.session.project.readFile(allocator, "strings.json", 1 << 16);
    defer allocator.free(held);
    try expectEqualStrings(broken, held);
    try fixture.write("strings.json", "{\"play\":\"Play\"}");
    try fixture.ops().setString(.{ .key = "back", .value = "Back" });
}

test "scene guard: set_string never writes over a strings.json a newer zigame wrote" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const newer = "{\"zigame_strings\":99,\"play\":\"Play\"}";
    try fixture.write("strings.json", newer);
    try std.testing.expectError(error.NewerFile, fixture.ops().setString(.{ .key = "back", .value = "Back" }));
    const held = try fixture.session.project.readFile(allocator, "strings.json", 1 << 16);
    defer allocator.free(held);
    try expectEqualStrings(newer, held);
    // The running game keeps the lines it has, and says why.
    fixture.sync();
    try expectEqual(@as(u32, 1), fixture.session.hot_reload.strings_failures);
    try expect(std.mem.indexOf(u8, fixture.session.hot_reload.lastProblem(), "a newer zigame wrote this strings file (its zigame_strings is 99, and this one reads up to 1)") != null);
}

test "the session's own settings writes are not read back as hand edits" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const watcher = fixture.session.watcher.?;
    try fixture.ops().setTheme(.{ .preset = "pixel" });
    try fixture.ops().setPerfSettings("{\"budget_ms\":12}");
    try fixture.ops().setInputMap(.{ .action = "dash", .keys = &.{"LShift"} });
    try fixture.ops().setString(.{ .key = "play", .value = "Play" });
    watcher.scanOnce();
    watcher.scanOnce();
    // Swallowed at the watcher: the engine said it was writing them.
    const changes = try watcher.drain(allocator);
    defer @TypeOf(watcher.*).freeChanges(allocator, changes);
    for (changes) |change| {
        try expect(!std.mem.eql(u8, change.path, "project.json"));
        try expect(!std.mem.eql(u8, change.path, "strings.json"));
    }
    _ = fixture.session.pump();
    try expectEqual(@as(u32, 0), fixture.session.hot_reload.manifest_reloads);
    try expectEqual(@as(u32, 0), fixture.session.hot_reload.strings_reloads);
    try expectEqualStrings("mono", fixture.session.theme.getFont());
}

test "a broken strings.json keeps the loaded lines; a deleted one shows @key lines as written" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write("strings.json", "{\"start\":\"Begin\"}\n");
    fixture.sync();
    try expectEqualStrings("Begin", fixture.session.strings.lookup("start").?);

    try fixture.write("strings.json", "{\n  \"start\": \"Begin\"\n  \"quit\": \"Leave\"\n}\n");
    fixture.sync();
    try expectEqual(@as(u32, 1), fixture.session.hot_reload.strings_failures);
    try expect(std.mem.startsWith(u8, fixture.session.hot_reload.lastProblem(), "strings.json:3: error: "));
    try expectEqualStrings("Begin", fixture.session.strings.lookup("start").?);

    const path = try std.fs.path.join(allocator, &.{ fixture.root, "strings.json" });
    defer allocator.free(path);
    try std.Io.Dir.cwd().deleteFile(std.testing.io, path);
    fixture.sync();
    try expect(fixture.session.strings.lookup("start") == null);
}

test "a screen file that does not load leaves the shown screen as it was" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.ops().showScreen(.{ .name = "title" });
    try fixture.write("ui/title.json", "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"components\":{\"Button\":{\"label\":7}}}]}");
    fixture.sync();
    try expectEqual(@as(u32, 1), fixture.session.hot_reload.screen_failures);
    try expect(std.mem.startsWith(u8, fixture.session.hot_reload.lastProblem(), "ui/title.json: error: "));
    try expect(fixture.session.screens.isShown("title"));
    try expectEqualStrings("Play", (try fixture.node("PlayButton")).text);
}

test "audio buses edited by hand while playing wait for Stop" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.ops().setPlayState(.playing);
    try fixture.setManifestKeyByHand("audio", "{\"buses\":{\"ambience\":0.5}}");
    fixture.sync();
    try expect(fixture.session.audio.?.busVolume("ambience") == null);
    try expect(fixture.session.hot_reload.audio_held);
    try fixture.ops().setPlayState(.stopped);
    try expectEqual(@as(?f32, 0.5), fixture.session.audio.?.busVolume("ambience"));
    try expect(!fixture.session.hot_reload.audio_held);
}

fn hasGit() bool {
    return test_project.hasGit();
}

test "undo of a theme checkpoint restyles the game: git's write is a change like any other" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.initWith(.{ .git = true });
    defer fixture.deinit();
    try fixture.ops().showScreen(.{ .name = "title" });
    try fixture.ops().setTheme(.{ .preset = "pixel" });
    const checkpoint = try fixture.ops().checkpoint(allocator, .{ .summary = "pixel theme" });
    defer Session.freeCheckpointResult(allocator, checkpoint);
    try expectEqualStrings("mono", (try fixture.node("PlayButton")).font);

    const undone = try fixture.session.undoLastCheckpoint(allocator);
    defer Session.freeUndoResult(allocator, undone);
    fixture.sync();
    try expectEqualStrings("sans", fixture.session.theme.getFont());
    // Undo reloads the scene, which takes its screens down; shown again, the
    // title wears the theme the file has now.
    try fixture.ops().showScreen(.{ .name = "title" });
    try expectEqualStrings("sans", (try fixture.node("PlayButton")).font);
}

test "the settings every reader takes from the live manifest follow a hand edit: window, rendering, net, snap, name" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.setManifestKeyByHand("window", "{\"title\":\"By hand\",\"width\":800,\"height\":600}");
    try fixture.setManifestKeyByHand("rendering", "{\"post_process\":{\"exposure\":2}}");
    try fixture.setManifestKeyByHand("net", "{\"tick_rate\":30}");
    try fixture.setManifestKeyByHand("editor", "{\"snap\":{\"grid\":2}}");
    try fixture.setManifestKeyByHand("name", "\"Renamed\"");
    fixture.sync();

    const manifest = fixture.session.project.manifest();
    // `get_window_settings` and the next run's window read the parsed manifest…
    const window = try fixture.ops().getWindowSettings(allocator);
    defer allocator.free(window);
    try expect(std.mem.indexOf(u8, window, "By hand") != null);
    // …every host passes this to the renderer each frame…
    try expectEqual(@as(f32, 2), manifest.rendering.?.post_process.?.exposure);
    // …the network driver reads this at a match's first frame…
    try expectEqual(@as(u32, 30), manifest.netSettings().tick_rate);
    // …the gizmo this, every frame, and the title bar this.
    try expectEqual(@as(f32, 2), @import("../project/editor_settings.zig").snapOf(manifest.editor).grid);
    try expectEqualStrings("Renamed", manifest.name);
}
