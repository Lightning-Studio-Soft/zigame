//! `zigame input <dir> set|context|ls|rm` on a real project: a row of the
//! input map and a context written from the command line are what the file
//! says and what `ls` prints, and a row nobody can read changes nothing.
const std = @import("std");
const args = @import("args.zig");
const input_commands = @import("input_commands.zig");
const ops_mod = @import("../ops/ops.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *ops_mod.Session,
    arena: std.heap.ArenaAllocator,
    output: std.Io.Writer.Allocating,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        var project = try ops_mod.Project.createWithOptions(allocator, buffer[0..length], "empty", "Buttons", .{ .git = false });
        project.deinit();
        const session = try ops_mod.Session.open(allocator, std.testing.io, buffer[0..length]);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .session = session, .arena = .init(allocator), .output = .init(allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.output.deinit();
        self.arena.deinit();
        self.session.deinit();
        self.tmp.cleanup();
    }

    /// Run `zigame input . <words>`: the exit code, and what it printed in `said`.
    fn run(self: *Fixture, words: []const []const u8) !u8 {
        self.output.clearRetainingCapacity();
        const arena = self.arena.allocator();
        const argv = try std.mem.concat(arena, []const u8, &.{ &.{ "input", "." }, words });
        return input_commands.run(arena, self.session, try args.parse(argv), &self.output.writer);
    }

    fn said(self: *Fixture, text: []const u8) !void {
        if (std.mem.indexOf(u8, self.output.written(), text) != null) return;
        std.debug.print("no \"{s}\" in:\n{s}\n", .{ text, self.output.written() });
        return error.NotSaid;
    }

    /// The `input` section of `project.json` as it is on the disk.
    fn file(self: *Fixture) !std.json.ObjectMap {
        const arena = self.arena.allocator();
        const text = try self.session.project.readFile(arena, "project.json", 1 << 20);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
        return parsed.object.get("input").?.object;
    }
};

test "an action's trigger and its contexts from the command line are its row in project.json, and ls prints them" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "context", "on_foot", "on" }));
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "context", "driving", "priority=1", "alone" }));
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "set", "throw", "--keys", "E", "{\"trigger\":\"hold\",\"seconds\":0.4,\"contexts\":[\"on_foot\"]}" }));
    try fixture.said("throw rebound");

    const input = try fixture.file();
    const contexts = input.get("contexts").?.array.items;
    try expectEqual(@as(usize, 2), contexts.len);
    try expect(contexts[0].object.get("on").?.bool);
    try expect(contexts[0].object.get("priority") == null);
    try expectEqual(@as(i64, 1), contexts[1].object.get("priority").?.integer);
    try expect(contexts[1].object.get("alone").?.bool);
    const row = input.get("throw").?.object;
    try std.testing.expectEqualStrings("hold", row.get("trigger").?.string);
    try expectEqual(@as(f64, 0.4), row.get("seconds").?.float);
    try std.testing.expectEqualStrings("on_foot", row.get("contexts").?.array.items[0].string);

    try expectEqual(@as(u8, 0), try fixture.run(&.{"ls"}));
    try fixture.said("[hold 0.4 s, in on_foot]");
    try fixture.said("driving       priority 1, alone");
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "ls", "--json" }));
    const listed = try std.json.parseFromSliceLeaky(std.json.Value, fixture.arena.allocator(), fixture.output.written(), .{});
    try std.testing.expectEqualStrings("on_foot", listed.array.items[0].object.get("context").?.string);
    const last = listed.array.items[listed.array.items.len - 1].object;
    try std.testing.expectEqualStrings("throw", last.get("action").?.string);
    try std.testing.expectEqualStrings("hold", last.get("trigger").?.string);
}

test "a context's words are undone with =off, it goes with rm once no action is in it, and a bad word changes nothing" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "context", "swimming", "on", "priority=2" }));
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "context", "swimming", "on=off" }));
    try expect((try fixture.file()).get("contexts").?.array.items[0].object.get("on") == null);
    try expectEqual(@as(i64, 2), (try fixture.file()).get("contexts").?.array.items[0].object.get("priority").?.integer);

    try expectEqual(@as(u8, 2), try fixture.run(&.{ "context", "swimming", "loud" }));
    try fixture.said("priority=N, on, alone, menus");
    try expectEqual(@as(u8, 2), try fixture.run(&.{ "context", "swimming", "priority=high" }));
    try expectEqual(@as(u8, 2), try fixture.run(&.{ "set", "dive", "--keys", "Q", "{\"trigger\":\"twice\"}" }));
    try fixture.said("trigger");
    try expectEqual(@as(u8, 2), try fixture.run(&.{ "set", "dive", "--keys", "Q", "hold" }));
    try fixture.said("JSON");
    try expect((try fixture.file()).get("dive") == null);

    try expectEqual(@as(u8, 0), try fixture.run(&.{ "set", "dive", "--keys", "Q", "{\"contexts\":[\"swimming\"]}" }));
    try expectEqual(@as(u8, 1), try fixture.run(&.{ "context", "swimming", "rm" }));
    try expect((try fixture.file()).get("contexts") != null);
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "rm", "dive" }));
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "context", "swimming", "rm" }));
    try expect((try fixture.file()).get("contexts") == null);
}

test "what a game says of its controllers, from the command line: a pattern, the lights, a lost one and joining" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "rumble", "cannon", "1,0.6,0.15", "0,0,0.05", "0.4,0.1,0.3,0,1" }));
    try fixture.said("rumble pattern cannon set");
    // A `#` starts a comment in a shell, so it may be left out.
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "lights", "2b7bff", "#ff4030" }));
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "lost_controller", "pause" }));
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "drop_in", "on" }));
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "set", "fire", "--axes", "righttrigger", "{\"feel\":\"weapon\"}" }));
    const input = try fixture.file();
    try std.testing.expectEqualStrings("cannon", input.get("rumbles").?.array.items[0].object.get("name").?.string);
    try expectEqual(@as(usize, 3), input.get("rumbles").?.array.items[0].object.get("beats").?.array.items.len);
    try std.testing.expectEqualStrings("#ff4030", input.get("lights").?.array.items[1].string);
    try std.testing.expectEqualStrings("pause", input.get("lost_controller").?.string);
    try expect(input.get("drop_in").?.bool);
    try std.testing.expectEqualStrings("weapon", input.get("fire").?.object.get("feel").?.string);
    try expectEqual(@as(u8, 0), try fixture.run(&.{"ls"}));
    for ([_][]const u8{ "rumble pattern cannon: 3 beat(s), 0.5 s", "player 1's light: #2b7bff", "player 2's light: #ff4030", "a lost controller pauses the game", "a controller joins during play" }) |line| try fixture.said(line);

    // What cannot be changes nothing and says what can.
    try expectEqual(@as(u8, 2), try fixture.run(&.{ "rumble", "cannon", "9,0,1" }));
    try fixture.said("a beat is");
    try expectEqual(@as(u8, 2), try fixture.run(&.{ "lights", "red" }));
    try fixture.said("input.lights is up to 8 colours");
    try expectEqual(@as(u8, 2), try fixture.run(&.{ "lost_controller", "wait" }));
    try fixture.said("pause or go_on");
    try expectEqual(@as(u8, 2), try fixture.run(&.{ "drop_in", "maybe" }));
    try expectEqual(@as(u8, 2), try fixture.run(&.{ "set", "fire", "{\"feel\":\"soft\"}" }));
    try fixture.said("resist, weapon or buzz");
    try std.testing.expectEqualStrings("weapon", (try fixture.file()).get("fire").?.object.get("feel").?.string);

    // Back to nothing: the file has none of it.
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "rumble", "cannon", "rm" }));
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "lights", "off" }));
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "lost_controller", "go_on" }));
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "drop_in", "off" }));
    const after = try fixture.file();
    for ([_][]const u8{ "rumbles", "lights", "lost_controller", "drop_in" }) |name| try expect(after.get(name) == null);
    try expectEqual(@as(u8, 1), try fixture.run(&.{ "rumble", "cannon", "rm" }));
}

test "which controls a player has, from the command line: the engine's own by name, one more with its action, and all of them again" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "controls", "horizontal,jump" }));
    try fixture.said("the player's controls: Horizontal jump\n");
    const names = (try fixture.file()).get("controls").?.array.items;
    try expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("Horizontal", names[0].string);
    // The list says it, so no row does.
    try expect((try fixture.file()).get("fire").?.object.get("player") == null);
    try expectEqual(@as(u8, 0), try fixture.run(&.{"ls"}));
    try fixture.said("the player's controls: Horizontal jump\n");
    try fixture.said("[not the player's to change]");

    // A new action is the player's, and one that goes is no name in the list.
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "set", "dash", "--keys", "E" }));
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "set", "jump", "{\"player\":false}" }));
    try expectEqual(@as(u8, 0), try fixture.run(&.{"ls"}));
    try fixture.said("the player's controls: Horizontal dash\n");
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "rm", "dash" }));
    try expectEqual(@as(usize, 1), (try fixture.file()).get("controls").?.array.items.len);

    // What no action is called changes nothing.
    try expectEqual(@as(u8, 1), try fixture.run(&.{ "controls", "Horizontal", "jupm" }));
    try expectEqual(@as(usize, 1), (try fixture.file()).get("controls").?.array.items.len);
    // Nor does an action called like the list, or a second list of that name.
    try expectEqual(@as(u8, 1), try fixture.run(&.{ "set", "controls", "--keys", "F1" }));
    try expect((try fixture.file()).get("controls").? == .array);

    try expectEqual(@as(u8, 0), try fixture.run(&.{ "controls", "all" }));
    try fixture.said("every action is a control of the player's");
    try expect((try fixture.file()).get("controls") == null);
    try expect((try fixture.file()).get("jump").?.object.get("player") == null);
}
