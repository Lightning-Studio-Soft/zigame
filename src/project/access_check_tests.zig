//! Tests for what `zigame check` says a game lacks for its players
//! (`project/access_check.zig`): each finding once, with what to do about it,
//! and nothing at all about a game that has it.
const std = @import("std");
const access_check = @import("access_check.zig");
const project_mod = @import("project.zig");
const strings_mod = @import("../ui/strings.zig");
const templates = @import("templates.zig");
const validate = @import("validate.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    project: project_mod.Project,

    fn init(template: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
        return .{ .tmp = tmp, .project = try project_mod.Project.createWithOptions(allocator, root, template, "Everybody", .{ .git = false }) };
    }

    fn deinit(self: *Fixture) void {
        self.project.deinit();
        self.tmp.cleanup();
    }

    /// What is said, a line each, its file before it.
    fn said(self: *Fixture, out: *std.Io.Writer.Allocating) ![]const u8 {
        out.clearRetainingCapacity();
        var table = strings_mod.empty(allocator);
        defer table.deinit();
        if (self.project.readFile(allocator, strings_mod.file_name, 1 << 20)) |bytes| {
            defer allocator.free(bytes);
            table.deinit();
            table = try strings_mod.fromJson(allocator, bytes);
        } else |_| {}
        const list = try access_check.diagnose(allocator, &self.project, &table);
        defer validate.freeDiagnostics(allocator, list);
        for (list) |item| {
            try expectEqual(.info, item.severity);
            try out.writer.print("{s}: {s}\n", .{ item.path orelse "-", item.message });
        }
        return out.written();
    }

    fn expectSaid(self: *Fixture, wanted: []const u8) !void {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try expectEqualStrings(wanted, try self.said(&out));
    }
};

fn screen(comptime components: []const u8) []const u8 {
    return "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Screen\",\"parent\":null,\"components\":{\"Screen\":{}," ++ components ++ "}}]}";
}

fn hero(comptime components: []const u8) []const u8 {
    return "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Hero\",\"parent\":null,\"components\":{" ++ components ++ "}}]}";
}

test "access_check: a new project from any template lacks nothing for its players" {
    for (&templates.all) |*template| {
        errdefer std.debug.print("the template {s}\n", .{template.name});
        var fixture = try Fixture.init(template.name);
        defer fixture.deinit();
        try fixture.expectSaid("");
    }
}

test "access_check: a menu without a way to the ready pages is told how to show them, until it has one" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    // A game without a screen has no menu yet.
    try fixture.expectSaid("");
    try fixture.project.writeFile("ui/pause.json", screen("\"Text\":{\"text\":\"Paused\"}"));
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try expect(std.mem.indexOf(u8, try fixture.said(&out), "their keys and buttons, the size of words") != null);
    try expect(std.mem.indexOf(u8, out.written(), "{\"on\": \"click\", \"do\": \"show_screen\", \"target\": \"controls\"}") != null);

    try fixture.project.writeFile("ui/pause.json", screen("\"Button\":{\"label\":\"Controls\",\"reactions\":[{\"on\":\"click\",\"do\":\"show_screen\",\"target\":\"controls\"}]}"));
    try expect(std.mem.indexOf(u8, try fixture.said(&out), "\"target\": \"accessibility\"") != null);
    try expect(std.mem.indexOf(u8, out.written(), "keys and buttons") == null);

    // The page as a part of the game's own, or from a script, is one too.
    try fixture.project.writeFile("ui/options.json", screen("\"SettingsPage\":{\"pages\":\"seeing\"}"));
    try fixture.expectSaid("");
    try fixture.project.writeFile("ui/options.json", screen("\"SettingsPage\":{\"pages\":\"touch\"}"));
    try expect((try fixture.said(&out)).len > 0);
    try fixture.project.writeFile("scripts/menu.lua", "function on_click() zigame.ui.show('accessibility') end");
    try fixture.expectSaid("");
}

test "access_check: words that name a key say which action's picture to show, and other words nothing" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try fixture.project.setManifestKey(allocator, "input", "{\"lost_controller\":\"pause\",\"use\":{\"keys\":[\"E\"],\"buttons\":[\"north\"]},\"run\":{\"keys\":[\"Left Shift\"],\"buttons\":[\"west\"]},\"Horizontal\":{\"kind\":\"axis\",\"keys\":[\"D\"],\"negative_keys\":[\"A\"],\"axes\":[\"leftx\"]}}");
    try fixture.project.writeFile("scenes/hall.json",
        \\{"zigame_scene":1,"entities":[
        \\ {"id":0,"name":"Door","components":{"Label":{"text":"Press E to open"}}},
        \\ {"id":1,"name":"Other","components":{"Label":{"text":"Press E to open"}}},
        \\ {"id":2,"name":"Sign","components":{"Label":{"text":"Hold the Shift key and run"}}},
        \\ {"id":3,"name":"Post","components":{"Label":{"text":"WASD to move"}}},
        \\ {"id":4,"name":"Right","components":{"Label":{"text":"Press {action:use} to open, press a button, or press on. E is a letter."}}},
        \\ {"id":5,"name":"Free","components":{"Label":{"text":"Press Q: nothing has it."}}}
        \\]}
    );
    try fixture.project.writeFile("strings.json", "{ \"hint.run\": \"[SHIFT] faster\" }");
    try fixture.expectSaid(
        "scenes/hall.json: \"Press E to open\" names E, and a player may have given use another button: write {action:use} for it\n" ++
            "scenes/hall.json: \"Hold the Shift key and run\" names Shift, and a player may have given run another button: write {action:run} for it\n" ++
            "scenes/hall.json: \"WASD to move\" names WASD, and a player may have given Horizontal another button: write {action:Horizontal} for it\n" ++
            "strings.json: \"[SHIFT] faster\" names SHIFT, and a player may have given run another button: write {action:run} for it\n",
    );
}

test "access_check: a voice without words, a controller nobody waits for, a control only one device has, colours nobody can read" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try fixture.project.writeFile("scenes/hall.json",
        \\{"zigame_scene":1,"entities":[
        \\ {"id":0,"name":"Mira","components":{"AudioSource":{"clip":"assets/voice/gate.wav","bus":"voice"}}},
        \\ {"id":1,"name":"Again","components":{"AudioSource":{"clip":"assets/voice/gate.wav","bus":"voice"}}},
        \\ {"id":2,"name":"Guard","components":{"AudioSource":{"clip":"assets/voice/halt.wav","bus":"voice"}}},
        \\ {"id":3,"name":"Drip","components":{"AudioSource":{"clip":"assets/drip.wav"}}}
        \\]}
    );
    try fixture.expectSaid("subtitles.json: 2 recordings on the voice bus have no words for somebody who does not hear: assets/voice/gate.wav, assets/voice/halt.wav (the subtitles tool, or `zigame subtitles . set assets/voice/gate.wav \"…\" speaker=…`)\n");
    try fixture.project.writeFile("subtitles.json", "{ \"sounds\": { \"assets/voice/gate.wav\": \"Open.\", \"assets/voice/halt.wav\": \"Halt!\" } }");
    try fixture.expectSaid("");

    try fixture.project.setManifestKey(allocator, "input", "{\"jump\":{\"keys\":[\"Space\"],\"buttons\":[\"south\"]},\"map\":{\"keys\":[\"M\"]},\"debug\":{\"keys\":[\"F3\"],\"player\":false},\"crouch\":{\"buttons\":[\"east\"]}}");
    try fixture.expectSaid(
        "project.json: a controller that runs out of power leaves the game going without its player: \"lost_controller\": \"pause\" in input stops it until they are back\n" ++
            "project.json: input has no controller button for map: give each one (\"buttons\": [\"north\"]), or \"player\": false when it is no control of a player's\n" ++
            "project.json: input has no key for crouch: give each one (\"keys\": [\"E\"])\n",
    );
    // A game for the keyboard alone is one on purpose.
    try fixture.project.setManifestKey(allocator, "input", "{\"jump\":{\"keys\":[\"Space\"]}}");
    try fixture.expectSaid("");

    try fixture.project.setManifestKey(allocator, "theme", "{\"text\":\"#8a8a8a\",\"surface\":\"#5a5a5a\",\"background\":\"#101010\",\"accent\":\"#c8a000\",\"danger\":\"#e88000\"}");
    try fixture.expectSaid(
        "project.json: the theme's text is hard to read on its surface: a contrast of 2.0, and words need 4.5\n" ++
            "project.json: the theme's accent and danger look the same to somebody who does not see red: make one of them lighter\n" ++
            "project.json: the theme's accent and danger look the same to somebody who does not see green: make one of them lighter\n",
    );
}

test "access_check: a game on the engine's own actions is told to name the ones it has, once something listens to them" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try fixture.project.writeFile("ui/pause.json", screen("\"SettingsPage\":{}"));
    try fixture.expectSaid("");
    // The names a script has in quotes, however it asks; one in a comment ends
    // nothing, and `pause` is the menus' own.
    try fixture.project.writeFile("scripts/hero.lua", "-- it's their turn\nfunction update() move(zigame.input.player(2).axis('Horizontal')) if down(\"jump\") or down(\"pause\") then hop(\"up high\") end end");
    try fixture.expectSaid("project.json: the player's page of keys and buttons has 7 rows, and nothing in this game listens to 4 of them: name the actions it has, \"controls\": [\"Horizontal\", \"jump\"] in input as far as its scenes and scripts show\n");
    // What a component listens to is written nowhere, and is there.
    try fixture.project.writeFile("scenes/main.json", hero("\"PlayerController\":{\"preset\":\"first_person\"},\"Shooter\":{}"));
    try fixture.expectSaid("project.json: the player's page of keys and buttons has 7 rows, and nothing in this game listens to 1 of them: name the actions it has, \"controls\": [\"Horizontal\", \"Vertical\", \"jump\", \"LookX\", \"LookY\", \"fire\"] in input as far as its scenes and scripts show\n");
    try fixture.project.writeFile("scenes/door.json", hero("\"Switch\":{\"mode\":\"interact\"}"));
    try fixture.expectSaid("");
    for ([_][]const u8{ "scenes/main.json", "scenes/door.json" }) |path| try fixture.project.writeFile(path, hero("\"Transform\":{}"));

    // The list, an action of its own or one given up: somebody has thought of it.
    for ([_][]const u8{
        "{\"lost_controller\":\"pause\",\"controls\":[\"Horizontal\"]}",
        "{\"lost_controller\":\"pause\",\"dash\":{\"keys\":[\"E\"],\"buttons\":[\"east\"]}}",
    }) |input| {
        try fixture.project.setManifestKey(allocator, "input", input);
        try fixture.expectSaid("");
    }
}

test "access_check: a control that a scene listens to and the list leaves out is named, unless the list has it by another name" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const list = "{\"lost_controller\":\"pause\",\"controls\":[\"Horizontal\",\"jump\"]}";
    try fixture.project.setManifestKey(allocator, "input", list);
    // A side view that lets nobody step into its depth has two directions; one
    // that does has four.
    try fixture.project.writeFile("scenes/main.json", hero("\"PlayerController\":{},\"CharacterBody\":{\"lock_2d\":true}"));
    try fixture.expectSaid("");
    try fixture.project.writeFile("scenes/main.json", hero("\"PlayerController\":{},\"CharacterBody\":{\"lock_2d\":false}"));
    try fixture.expectSaid("project.json: the scenes listen to Vertical, and a player can neither change it nor press it on a phone: \"controls\" in input leaves it out, or \"player\": false\n");
    try fixture.project.writeFile("scenes/main.json", hero("\"Vehicle\":{\"throttle_action\":\"right\",\"steer_action\":\"\",\"handbrake_action\":\"LookY\"}"));
    try fixture.expectSaid("project.json: the scenes listen to LookY, and a player can neither change it nor press it on a phone: \"controls\" in input leaves it out, or \"player\": false\n");
    // Looking around is no row of the page, and is there all the same.
    try fixture.project.writeFile("scenes/main.json", hero("\"PlayerController\":{\"preset\":\"third_person\"}"));
    try fixture.expectSaid("project.json: the scenes listen to Vertical, LookX, LookY, and a player can neither change them nor press them on a phone: \"controls\" in input leaves them out, or \"player\": false\n");
    try fixture.project.setManifestKey(allocator, "input", "{\"lost_controller\":\"pause\",\"controls\":[\"Horizontal\",\"Vertical\",\"jump\",\"LookX\",\"LookY\"]}");
    try fixture.expectSaid("");
    try fixture.project.setManifestKey(allocator, "input", list);
    // A key for whoever makes the game is left out on purpose, and a script
    // alone knows it.
    try fixture.project.writeFile("scenes/main.json", hero("\"PlayerController\":{\"vertical_action\":\"\"}"));
    try fixture.project.writeFile("scripts/cheat.lua", "function update() if zigame.input.pressed('fire') then win() end end");
    try fixture.expectSaid("");
}
