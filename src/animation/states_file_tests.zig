//! Machine files by path: read once from the project, a bad one warned about
//! once, and read afresh when it changes.
const std = @import("std");
const library_mod = @import("library.zig");
const log = @import("../util/log.zig");
const puppet = @import("puppet_fixture.zig");
const hero_json = @import("states_tests.zig").hero_json;

const testing = std.testing;

test "states file: a machine is read from the project once, and again when its file changes" {
    var project = try puppet.PuppetProject.init();
    defer project.deinit();
    try project.tmp.dir.createDirPath(testing.io, "assets/animations");
    try project.tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/animations/hero.states.json", .data = hero_json });
    var library = library_mod.Library.init(testing.allocator);
    defer library.deinit();
    library.setRoot(project.root());

    const machine = library.machine("assets/animations/hero.states.json").?;
    try testing.expectEqual(@as(usize, 6), machine.stateList().len);
    try testing.expectEqual(machine, library.machine("assets/animations/hero.states.json").?);

    try project.tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/animations/hero.states.json", .data = "{\"states\": [{\"name\": \"Idle\", \"clip\": \"Stand\"}]}" });
    // Until the watcher says so, the one read stays.
    try testing.expectEqual(@as(usize, 6), library.machine("assets/animations/hero.states.json").?.stateList().len);
    library.invalidate("assets/animations/hero.states.json");
    try testing.expectEqual(@as(usize, 1), library.machine("assets/animations/hero.states.json").?.stateList().len);
}

test "states file: a missing, broken or escaping file is no machine, and stays none until it changes" {
    var project = try puppet.PuppetProject.init();
    defer project.deinit();
    var library = library_mod.Library.init(testing.allocator);
    defer library.deinit();
    library.setRoot(project.root());
    try testing.expect(library.machine("") == null);
    try testing.expect(library.machine("assets/none.json") == null);
    try testing.expect(library.machine("../outside.json") == null);
    try project.tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/broken.json", .data = "{\"states\": 3}" });
    try testing.expect(library.machine("assets/broken.json") == null);
    try project.tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/broken.json", .data = "{}" });
    try testing.expect(library.machine("assets/broken.json") == null);
    library.invalidate("assets/broken.json");
    try testing.expectEqual(@as(usize, 0), library.machine("assets/broken.json").?.stateList().len);
}

test "states file: an event with too long a name is told in the log, and the character has the rest of its machine" {
    var project = try puppet.PuppetProject.init();
    defer project.deinit();
    const long: [96]u8 = @splat('m');
    const text = try std.fmt.allocPrint(testing.allocator,
        \\{{"states": [{{"name": "Idle", "clip": "Stand"}}], "events": [{{"state": "Idle", "name": "step"}}, {{"state": "Idle", "name": "{s}"}}, {{"state": "Idle", "name": "{s}"}}]}}
    , .{ &long, &long });
    defer testing.allocator.free(text);
    try project.tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/hero.states.json", .data = text });
    var library = library_mod.Library.init(testing.allocator);
    defer library.deinit();
    library.setRoot(project.root());
    var line: [512]u8 = undefined;
    _ = log.last.take(&line);
    const machine = library.machine("assets/hero.states.json").?;
    try testing.expectEqual(@as(usize, 1), machine.stateList().len);
    try testing.expectEqual(@as(usize, 1), machine.eventList().len);
    try testing.expectEqualStrings("assets/hero.states.json: event 2 (\"" ++ long ++ "\") is left out: its name is 96 letters long, and the most is 95 (1 more is too)", log.last.take(&line));
}
