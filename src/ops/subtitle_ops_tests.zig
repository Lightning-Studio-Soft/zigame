//! Tests for the words of a running game's sounds (`ops/subtitle_ops.zig`),
//! without a sound device and without a recording: neither is needed for them.
const std = @import("std");
const api = @import("api.zig");
const action_play_tests = @import("action_play_tests.zig");
const components = @import("../components/mod.zig");
const ops_mod = @import("ops.zig");
const subtitle_ops = @import("subtitle_ops.zig");
const StateSnapshot = @import("../net/state_snapshot.zig").StateSnapshot;
const ui = @import("../ui/mod.zig");

const Game = action_play_tests.Game;
const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const words =
    \\{
    \\  "speakers": { "Mira": { "name": "@mira", "color": "#ff8040" } },
    \\  "sounds": {
    \\    "assets/gate.wav": { "speaker": "Mira", "text": "The gate is open." },
    \\    "assets/storm.wav": "[thunder]",
    \\    "assets/theme.wav": "[a slow waltz]",
    \\    "assets/intro.wav": { "speaker": "Mira", "lines": [
    \\      { "text": "We have one night." }, { "at": 0.5, "text": "Press {action:jump} when I say so." }, { "at": 1, "text": "Now!" } ] }
    \\  }
    \\}
;

/// A playing game whose sounds have words.
const Told = struct {
    game: Game,

    fn init() !Told {
        var game = try Game.init("{ \"jump\": { \"keys\": [\"Space\"] } }");
        errdefer game.deinit();
        try game.session.project.writeFile("subtitles.json", words);
        subtitle_ops.load(game.session);
        return .{ .game = game };
    }

    fn deinit(self: *Told) void {
        self.game.deinit();
    }

    fn step(self: *Told, count: u32) !void {
        try self.game.session.ops().step(count);
    }

    /// An entity with these components, from the running game's own hand.
    fn spawn(self: *Told, name: []const u8, json: []const u8) !api.Entity {
        return self.game.session.ops().spawn(.{ .name = name, .components_json = json });
    }

    /// What is on the screen, a box a line, its speaker before it.
    fn shown(self: *Told, buffer: []u8) ![]const u8 {
        return self.shownAt(1280, 720, buffer);
    }

    fn shownAt(self: *Told, width: u32, height: u32, buffer: []u8) ![]const u8 {
        var nodes: std.ArrayList(ui.layout.Node) = .empty;
        defer nodes.deinit(self.game.session.allocator);
        try self.game.session.presentationNodes(width, height, &nodes);
        var writer: std.Io.Writer = .fixed(buffer);
        for (nodes.items) |*node| {
            var plain: [400]u8 = undefined;
            const text = ui.button_run.plain(node.text, .{}, &plain);
            if (std.mem.eql(u8, node.name, "Subtitle.speaker")) try writer.print("{s}: ", .{text});
            if (std.mem.eql(u8, node.name, "Subtitle.words")) try writer.print("{s}\n", .{text});
            if (std.mem.eql(u8, node.name, "Subtitle.turn")) try writer.print("{s}\n", .{text});
        }
        return writer.buffered();
    }

    fn expectShown(self: *Told, wanted: []const u8) !void {
        var buffer: [2048]u8 = undefined;
        try expectEqualStrings(wanted, try self.shown(&buffer));
    }

    fn option(self: *Told, name: []const u8, value: []const u8) !void {
        const settings = try self.game.session.ops().playerSettings(allocator, .{ .option = name, .value = value });
        defer settings.deinit();
        try expectEqualStrings("", settings.refused);
    }

    /// The trace's rows about words, a line each.
    fn rows(self: *Told, buffer: []u8) ![]const u8 {
        const records = try self.game.session.ops().events(allocator, .{ .kind = "subtitle", .max = 100 });
        defer Session.freeEventRecords(allocator, records);
        var writer: std.Io.Writer = .fixed(buffer);
        for (records) |record| try writer.print("{s} {s}\n", .{ if (record.entity_name.len > 0) record.entity_name else "-", record.detail_json });
        return writer.buffered();
    }
};

test "subtitle_ops: a source says its words when it is switched on, and falls silent with it" {
    var told = try Told.init();
    defer told.deinit();
    const session = told.game.session;
    const gate = try told.spawn("Gate", "{\"Transform\":{},\"AudioSource\":{\"clip\":\"assets/gate.wav\",\"play_on_start\":false}}");
    try told.step(3);
    try told.expectShown("");
    try session.ops().setComponent(.{ .entity = gate, .component = "AudioSource", .fields_json = "{\"play_on_start\":true}" });
    try told.step(1);
    // No line of strings.json for her name yet: it is read as it is written.
    try told.expectShown("@mira: The gate is open.\n");
    try session.ops().setString(.{ .key = "mira", .value = "Mira of the Mill" });
    try told.expectShown("Mira of the Mill: The gate is open.\n");
    var buffer: [512]u8 = undefined;
    try expectEqualStrings("Gate {\"text\":\"The gate is open.\",\"speaker\":\"Mira\"}\n", try told.rows(&buffer));

    try session.ops().setComponent(.{ .entity = gate, .component = "AudioSource", .fields_json = "{\"play_on_start\":false}" });
    try told.step(1);
    try told.expectShown("");
    // On again it says them again, and gone it says nothing.
    try session.ops().setComponent(.{ .entity = gate, .component = "AudioSource", .fields_json = "{\"play_on_start\":true}" });
    try told.step(1);
    try told.expectShown("Mira of the Mill: The gate is open.\n");
    try session.ops().destroy(gate);
    try told.step(1);
    try told.expectShown("");

    // Stopped, nothing is said; played again, a source that is on is.
    _ = try told.spawn("Storm", "{\"Transform\":{},\"AudioSource\":{\"clip\":\"assets/storm.wav\"}}");
    try told.step(1);
    try told.expectShown("[thunder]\n");
    try session.ops().setPlayState(.stopped);
    try told.expectShown("");
}

test "subtitle_ops: a sound a scene names without its folder has its words too" {
    var told = try Told.init();
    defer told.deinit();
    _ = try told.spawn("Gate", "{\"AudioSource\":{\"clip\":\"gate.wav\",\"play_on_start\":true}}");
    try told.step(1);
    var buffer: [400]u8 = undefined;
    try expect(std.mem.indexOf(u8, try told.shown(&buffer), "The gate is open.") != null);
}

test "subtitle_ops: a script's sound, a row's, the music and a line of a script's own all have their words" {
    var told = try Told.init();
    defer told.deinit();
    const session = told.game.session;
    try session.project.writeFile("scripts/said.lua",
        \\function on_start(self)
        \\  zigame.audio.play("assets/gate.wav")
        \\  zigame.after(0.1, function() zigame.audio.play_at("assets/storm.wav", { 0, 0, -5 }) end)
        \\  zigame.after(0.2, function() zigame.subtitles.say("Too late.", { speaker = "A stranger", seconds = 1, from = self.entity }) end)
        \\  zigame.after(0.4, function() zigame.subtitles.clear() end)
        \\end
    );
    _ = try told.spawn("Voice", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/said.lua\"}}");
    try told.step(3);
    try told.expectShown("@mira: The gate is open.\n");
    try told.step(6);
    try told.expectShown("@mira: The gate is open.\n[thunder]\n");
    try told.step(6);
    try told.expectShown("@mira: The gate is open.\n[thunder]\nA stranger: Too late.\n");
    try told.step(12);
    try told.expectShown("");

    // A row's sound, which this project does not even have: its words are what
    // a player reads until somebody has recorded it.
    _ = try told.spawn("Bell", "{\"Transform\":{},\"Timer\":{\"duration\":0.05,\"running\":true,\"reactions\":[{\"on\":\"timer\",\"do\":\"play_sound\",\"target\":\"assets/storm.wav\",\"value\":\"1\"}]}}");
    try told.step(5);
    try told.expectShown("[thunder]\n");
    _ = try told.spawn("Band", "{\"Music\":{\"track\":\"assets/theme.wav\"}}");
    try told.step(3);
    var buffer: [1024]u8 = undefined;
    try expect(std.mem.indexOf(u8, try told.shown(&buffer), "[a slow waltz]\n") != null);
}

test "subtitle_ops: a cue's sound has its words, from where it is played, with a mixer or without one" {
    var told = try Told.init();
    defer told.deinit();
    const session = told.game.session;
    try session.project.writeFile("cues/open.cue.json", "{ \"sound\": \"assets/gate.wav\" }");
    try session.project.writeFile("cues/storm.cue.json", "{ \"sound\": \"assets/storm.wav\", \"flat\": true }");
    allocator.free(try session.ops().playCue(allocator, .{ .name = "open", .at = .{ 1, 2, 3 } }));
    const mixer = session.audio;
    defer session.audio = mixer;
    session.audio = null;
    allocator.free(try session.ops().playCue(allocator, .{ .name = "storm", .at = .{ 1, 2, 3 } }));
    try told.expectShown("@mira: The gate is open.\n[thunder]\n");
    const lines = session.subtitles.now.slice();
    try expectEqual([3]f32{ 1, 2, 3 }, lines[0].from.at);
    // What is played flat is heard from nowhere.
    try expect(lines[1].from == .nowhere);
}

test "subtitle_ops: a match that goes back has the words of then, and its ticks say theirs again" {
    var told = try Told.init();
    defer told.deinit();
    const session = told.game.session;
    const lines = &session.subtitles.now;
    const gate = try told.spawn("Gate", "{\"Transform\":{},\"AudioSource\":{\"clip\":\"assets/gate.wav\",\"play_on_start\":false,\"spatial\":false}}");
    subtitle_ops.heard(session, "assets/storm.wav", .nowhere, null);
    try told.step(5);
    const left = lines.slice()[0].left;
    const save = try StateSnapshot.capture(allocator, session);
    defer save.destroy(session);

    // It thunders again, in the place of the first, and the gate opens.
    var once: [2]u32 = undefined;
    for (0..2) |time| {
        try told.expectShown("[thunder]\n");
        subtitle_ops.heard(session, "assets/storm.wav", .nowhere, null);
        try session.ops().setComponent(.{ .entity = gate, .component = "AudioSource", .fields_json = "{\"play_on_start\":true}" });
        try told.step(20);
        try told.expectShown("[thunder]\n@mira: The gate is open.\n");
        const now: [2]u32 = .{ lines.slice()[0].left, lines.slice()[1].left };
        if (time == 0) once = now else try expectEqual(once, now);
        try save.restore(session);
    }
    // And when none of it happens, the first one stays as long as it had.
    try told.step(20);
    try told.expectShown("[thunder]\n");
    try expectEqual(left - 20, lines.slice()[0].left);
    try expect(once[0] > left - 20);
}

test "subtitle_ops: the lines of a sound come at their times, and wait while the game is paused" {
    var told = try Told.init();
    defer told.deinit();
    const session = told.game.session;
    _ = try told.spawn("Intro", "{\"Transform\":{},\"AudioSource\":{\"clip\":\"assets/intro.wav\"}}");
    try told.step(1);
    try told.expectShown("@mira: We have one night.\n");
    try told.step(29);
    try told.expectShown("@mira: We have one night.\n");
    try told.step(1);
    try told.expectShown("@mira: Press [Space] when I say so.\n");
    try session.project.writeFile("ui/wait.json",
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Screen","parent":null,"components":{"Screen":{"name":"wait","pauses_world":true,"captures_input":true}}}]}
    );
    try session.ops().setComponent(.{ .entity = session.findEntityByName("Counts").?, .component = "Screens", .fields_json = "{\"screens\":[{\"name\":\"wait\",\"path\":\"ui/wait.json\"}]}" });
    try session.ops().showScreen(.{ .name = "wait" });
    try told.step(90);
    try told.expectShown("@mira: Press [Space] when I say so.\n");
    try session.ops().hideScreen(.{ .name = "wait" });
    try told.step(31);
    try told.expectShown("@mira: Now!\n");
}

test "subtitle_ops: a player reads them as they like, and the game is the same" {
    var digests: [2]u64 = undefined;
    for (&digests, 0..) |*digest, run| {
        var told = try Told.init();
        defer told.deinit();
        const session = told.game.session;
        if (run == 1) try told.option("subtitles", "off");
        _ = try told.spawn("Gate", "{\"Transform\":{},\"AudioSource\":{\"clip\":\"assets/gate.wav\"}}");
        try told.step(2);
        var buffer: [512]u8 = undefined;
        // Off is off for the eye; the trace has it either way.
        try told.expectShown(if (run == 1) "" else "@mira: The gate is open.\n");
        try expectEqualStrings("Gate {\"text\":\"The gate is open.\",\"speaker\":\"Mira\"}\n", try told.rows(&buffer));
        digest.* = session.stateDigest();
        if (run == 1) continue;
        try told.option("subtitles.speaker", "off");
        try told.expectShown("The gate is open.\n");
        var nodes: std.ArrayList(ui.layout.Node) = .empty;
        defer nodes.deinit(session.allocator);
        var sizes: [2]f32 = undefined;
        for (&sizes, [_][]const u8{ "1", "2" }) |*size, value| {
            try told.option("subtitles.size", value);
            nodes.clearRetainingCapacity();
            try session.presentationNodes(1920, 1080, &nodes);
            size.* = nodes.items[nodes.items.len - 1].text_size;
        }
        try expectEqual(sizes[0] * 2, sizes[1]);
        try told.option("subtitles.background", "0");
        nodes.clearRetainingCapacity();
        try session.presentationNodes(1920, 1080, &nodes);
        for (nodes.items) |*node| try expect(!std.mem.eql(u8, node.name, "Subtitle"));
    }
    try expectEqual(digests[0], digests[1]);
}

test "subtitle_ops: an arrow turns the player to a voice that is out of the picture, and one too far off is not heard" {
    var told = try Told.init();
    defer told.deinit();
    const session = told.game.session;
    _ = try told.spawn("Eye", "{\"Transform\":{\"position\":[0,2,0]},\"Camera\":{\"active\":true,\"priority\":9},\"AudioListener\":{}}");
    const Place = struct { at: [3]f32, turn: []const u8 };
    for ([_]Place{
        .{ .at = .{ 0, 2, -10 }, .turn = "" },
        .{ .at = .{ -30, 2, -4 }, .turn = "[left]\n" },
        .{ .at = .{ 30, 2, 4 }, .turn = "[right]\n" },
        .{ .at = .{ 2, 2, 20 }, .turn = "[behind]\n[behind]\n" },
        .{ .at = .{ 0, 2.5, 0.4 }, .turn = "" },
    }) |place| {
        errdefer std.debug.print("at {any}\n", .{place.at});
        const json = try std.fmt.allocPrint(allocator, "{{\"Transform\":{{\"position\":[{d},{d},{d}]}},\"AudioSource\":{{\"clip\":\"assets/storm.wav\",\"spatial\":true,\"max_distance\":40}}}}", .{ place.at[0], place.at[1], place.at[2] });
        defer allocator.free(json);
        const source = try told.spawn("Storm", json);
        try told.step(1);
        var buffer: [256]u8 = undefined;
        var wanted: [64]u8 = undefined;
        try expectEqualStrings(try std.fmt.bufPrint(&wanted, "[thunder]\n{s}", .{place.turn}), try told.shown(&buffer));
        try session.ops().destroy(source);
        try told.step(1);
    }
    try told.option("subtitles.direction", "off");
    _ = try told.spawn("Storm", "{\"Transform\":{\"position\":[-30,2,-4]},\"AudioSource\":{\"clip\":\"assets/storm.wav\",\"spatial\":true}}");
    _ = try told.spawn("Far", "{\"Transform\":{\"position\":[-300,2,-4]},\"AudioSource\":{\"clip\":\"assets/gate.wav\",\"spatial\":true,\"max_distance\":40}}");
    try told.step(1);
    try told.expectShown("[thunder]\n");
}

test "subtitle_ops: the file is read again when it changes, and one that does not load changes nothing" {
    var told = try Told.init();
    defer told.deinit();
    const session = told.game.session;
    try session.project.writeFile("subtitles.json", "{ \"place\": \"top\", \"sounds\": { \"assets/gate.wav\": \"The gate is shut.\" } }");
    subtitle_ops.reload(session);
    try expectEqual(@as(u32, 1), session.subtitles.reloads);
    _ = try told.spawn("Gate", "{\"Transform\":{},\"AudioSource\":{\"clip\":\"assets/gate.wav\"}}");
    try told.step(1);
    try told.expectShown("The gate is shut.\n");
    try session.project.writeFile("subtitles.json", "{ \"sounds\": ");
    subtitle_ops.reload(session);
    try expectEqual(@as(u32, 1), session.subtitles.failures);
    try expect(session.subtitles.book.?.find("assets/gate.wav") != null);
}

test "subtitle_ops: a game without words has nothing to draw, and none of the options to show" {
    var game = try Game.init("{ \"jump\": { \"keys\": [\"Space\"] } }");
    defer game.deinit();
    const session = game.session;
    subtitle_ops.load(session);
    _ = try session.ops().spawn(.{ .name = "Gate", .components_json = "{\"Transform\":{},\"AudioSource\":{\"clip\":\"assets/gate.wav\"}}" });
    try session.ops().step(5);
    try expect(!session.subtitles.isUsed());
    try expectEqual(@as(usize, 0), session.subtitles.sources.count());
    try expectEqual(@as(usize, 0), session.subtitles.now.slice().len);
}
