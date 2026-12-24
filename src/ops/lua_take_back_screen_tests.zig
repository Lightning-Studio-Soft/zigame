//! **A chunk that fails, and the windows over the game** (docs/SCRIPTING.md → "The agent's
//! Lua"; `lua_take_back.zig`, `ui.Stack.beginTrial`): what the player has typed, chosen,
//! scrolled and moved on a screen is in no file and in none of its widgets, and it is there
//! still. A chunk that stands shows and hides a screen just as a script does.
const std = @import("std");
const api = @import("api.zig");
const kit_mod = @import("screen_test_kit.zig");
const ui = @import("../ui/mod.zig");

const Kit = kit_mod.Kit;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A window over the running game that a player moves, searches and chooses in. It fades
/// out for half a second.
const bag =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Root","components":{"Screen":{"layer":"window","pauses_world":false,"captures_input":false,"interactive":"focus"}}},
    \\{"id":1,"name":"Bag","parent":0,"components":{"Panel":{"anchor":"top_left","pivot":"top_left","offset":[200,200],"size":[400,500],"width_mode":"pixels","height_mode":"pixels","layout":"column"},
    \\ "Window":{"title":"Bag"},"Motion":{"moves":[{"on":"hide","seconds":0.5,"ease":"linear"}]}}},
    \\{"id":2,"name":"Title","parent":1,"components":{"Text":{"text":"What you carry"}}},
    \\{"id":3,"name":"Find","parent":1,"components":{"TextField":{"placeholder":"Search"}}},
    \\{"id":4,"name":"Things","parent":1,"components":{"List":{"items":"things","select":"one","size":[380,300]}}},
    \\{"id":5,"name":"Row","parent":4,"components":{"Panel":{"size":[100,40],"height_mode":"pixels"}}},
    \\{"id":6,"name":"Thing","parent":5,"components":{"Text":{"text":"{item.name}"}}}]}
;
/// It is there and gone at once.
const note =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Root","components":{"Screen":{"layer":"window","pauses_world":false,"captures_input":false}}},
    \\{"id":1,"name":"Words","parent":0,"components":{"Text":{"text":"A note"}}}]}
;
const files = [_]kit_mod.File{
    .{ .path = "scenes/main.json", .text = kit_mod.gameScene("\"Screens\":{\"screens\":[]}") },
    .{ .path = "ui/bag.json", .text = bag },
    .{ .path = "ui/chest.json", .text = bag },
    .{ .path = "ui/note.json", .text = note },
    .{ .path = "ui/map.json", .text = note },
};
const names = [_][]const u8{ "bag", "chest", "note", "map" };

/// What a chunk of the agent's comes to.
fn agentRuns(kit: *Kit, source: []const u8) !api.RunLuaResult {
    return kit.session.agentOps().runLua(allocator, .{ .source = source });
}

/// `source` runs to its end, through the agent's door or a person's (no trial there).
fn runs(kit: *Kit, source: []const u8, door: enum { agent, person }) !void {
    const ops = if (door == .agent) kit.session.agentOps() else kit.session.ops();
    var result = try ops.runLua(allocator, .{ .source = source });
    defer result.deinit();
    try expectEqualStrings("", result.err);
}

fn write(kit: *Kit, letters: []const u8) !void {
    try kit.inject(.{ .kind = .text, .name = letters });
    try kit.step(2);
}

/// A step back in the field that is typed in: Ctrl+Z.
fn stepBack(kit: *Kit) !void {
    try kit.inject(.{ .kind = .key, .name = "Left Ctrl", .phase = .hold });
    try kit.step(1);
    try kit.tap(.{ .kind = .key, .name = "Z" }, 2);
    try kit.inject(.{ .kind = .key, .name = "Left Ctrl", .phase = .release });
    try kit.step(2);
}

/// What the player has on the bag, as a script reads it.
const what_it_has =
    \\return table.concat({ zigame.ui.get_text("bag", "Find"), (zigame.ui.selected("bag", "Things") or {}).name or "none", #zigame.ui.items("things"),
    \\  math.floor(zigame.ui.window("bag", "Bag").x + 0.5), zigame.ui.get_text("bag", "Title") }, ", ")
;

test "what the player typed, chose, scrolled and moved on a window is there after a chunk that fails, and nothing of the chunk" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    const session = kit.session;
    try runs(&kit, "local rows = {} for at = 1, 100 do rows[at] = { id = at, name = 'Thing ' .. at } end zigame.ui.set_items('things', rows)", .person);
    try kit.show("bag");
    try kit.step(2);
    try runs(&kit, "zigame.ui.set_window('bag', 'Bag', { x = 260 }) zigame.ui.select('bag', 'Things', 40) zigame.ui.scroll_to('bag', 'Things', 40) zigame.ui.set_focus('bag', 'Find')", .person);
    try kit.step(2);
    try write(&kit, "oil");
    const has = "\"oil, Thing 40, 100, 260, What you carry\"";
    try kit.expectLua(what_it_has, has);
    const window = session.screens.find("bag").?;
    const scroll = &window.view.lists.values()[0].scroll;
    const scrolled = scroll.*;
    try expect(scrolled.offset > 0);

    var failed = try agentRuns(&kit,
        \\zigame.ui.set_text("bag", "Find", "none")
        \\zigame.ui.set_text("bag", "Title", "Broken")
        \\zigame.ui.update_item("things", 40, { name = "Broken" })
        \\zigame.ui.remove_item("things", 1)
        \\zigame.ui.add_item("things", { id = "axe", name = "Axe" })
        \\zigame.ui.set_items("never", { { name = "Never" } })
        \\zigame.ui.hide("bag")
        \\zigame.ui.show("bag")
        \\zigame.ui.set_text("bag", "Find", "nobody")
        \\zigame.ui.set_focus("bag", "Things")
        \\zigame.ui.show("note")
        \\error("stop")
    );
    defer failed.deinit();
    try expect(std.mem.startsWith(u8, failed.err, "run_lua:12:"));
    for (failed.not_taken_back) |name| std.debug.print("named: {s}\n", .{name});
    try expectEqual(@as(usize, 0), failed.not_taken_back.len);
    try expectEqualSlices(*ui.Instance, &.{window}, session.screens.shown());
    try expectEqual(@as(usize, 0), session.screens.leaving.items.len);
    try kit.expectLua(what_it_has, has);
    try expect(session.screen_state.tables.find("never") == null);
    try expect(std.meta.eql(scrolled, scroll.*));
    try expect(window.layer == .window and window.interactive == .focus);

    // The next letter goes where the last one went, and the way back is there.
    try kit.step(2);
    try write(&kit, "s");
    try kit.expectLua("return zigame.ui.get_text('bag', 'Find')", "\"oils\"");
    for (0..2) |_| try stepBack(&kit);
    try kit.expectLua("return zigame.ui.get_text('bag', 'Find')", "\"\"");
    try kit.expectLua("return zigame.ui.selected('bag', 'Things').name", "\"Thing 40\"");
}

/// Shows, hides and toggles, one to five of them.
fn mixed(random: std.Random, buffer: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    for (0..random.uintLessThan(usize, 5) + 1) |_| {
        const call = ([_][]const u8{ "show", "hide", "toggle" })[random.uintLessThan(usize, 3)];
        writer.print("zigame.ui.{s}('{s}') ", .{ call, names[random.uintLessThan(usize, names.len)] }) catch unreachable;
    }
    return writer.buffered();
}

/// The same screens are up, and the same are on their way out, each as far.
fn expectAlike(one: *Kit, other: *Kit) !void {
    inline for (.{ "entries", "leaving" }) |which| {
        const mine = @field(one.session.screens, which).items;
        const theirs = @field(other.session.screens, which).items;
        try expectEqual(theirs.len, mine.len);
        for (theirs, mine) |there, here| {
            try expectEqualStrings(there.name(), here.name());
            try expectEqual(there.view.motions.clock, here.view.motions.clock);
            try expectEqual(there.view.motions.is_leaving, here.view.motions.is_leaving);
            try expectEqual(there.view.motions.tracks.count(), here.view.motions.tracks.count());
            for (there.view.motions.tracks.values(), here.view.motions.tracks.values()) |*wanted, *track| try expectEqual(wanted.leaves, track.leaves);
        }
    }
}

test "a chunk that stands shows and hides windows as a script does, and one that fails leaves each where it was" {
    var tried = try Kit.init(&files);
    defer tried.deinit();
    var plain = try Kit.init(&files);
    defer plain.deinit();
    var numbers = std.Random.DefaultPrng.init(11);
    const random = numbers.random();
    var went: usize = 0;
    for (0..24) |_| {
        var buffer: [256]u8 = undefined;
        const chunk = mixed(random, buffer[0..200]);
        const stops = try std.mem.concat(allocator, u8, &.{ chunk, "error('stop')" });
        defer allocator.free(stops);
        const up = try allocator.dupe(*ui.Instance, tried.session.screens.shown());
        defer allocator.free(up);
        const going = try allocator.dupe(*ui.Instance, tried.session.screens.leaving.items);
        defer allocator.free(going);
        var failed = try agentRuns(&tried, stops);
        defer failed.deinit();
        try expect(std.mem.indexOf(u8, failed.err, "stop") != null);
        try expectEqualSlices(*ui.Instance, up, tried.session.screens.shown());
        try expectEqualSlices(*ui.Instance, going, tried.session.screens.leaving.items);
        try expectAlike(&tried, &plain);

        try runs(&tried, chunk, .agent);
        try runs(&plain, chunk, .person);
        try expectAlike(&tried, &plain);
        went += tried.session.screens.leaving.items.len;
        const frames = random.uintLessThan(u32, 12) + 1;
        for ([_]*Kit{ &tried, &plain }) |kit| try kit.step(frames);
        try expectAlike(&tried, &plain);
    }
    // Some were caught on their way out, or this has shown little.
    try expect(went > 5);
}

test "what a chunk that fails did to a choice, a slider or a window's place stays, and is named" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try runs(&kit, "zigame.ui.set_items('things', { { name = 'Lamp' }, { name = 'Rope' } }) zigame.ui.show('bag')", .person);
    try kit.step(2);
    var failed = try agentRuns(&kit, "zigame.ui.select('bag', 'Things', 2) zigame.ui.set_window('bag', 'Bag', { x = 300 }) zigame.ui.add_item('things', { name = 'Oil' }) error('stop')");
    defer failed.deinit();
    try expectEqual(@as(usize, 2), failed.not_taken_back.len);
    try expectEqualStrings("zigame.ui.select", failed.not_taken_back[0]);
    try expectEqualStrings("zigame.ui.set_window", failed.not_taken_back[1]);
    try kit.expectLua("return zigame.ui.selected('bag', 'Things').name", "\"Rope\"");

    // One that asks is a script's own: a chunk is refused, so nothing of it stays.
    var asked = try agentRuns(&kit, "zigame.ui.ask('Burn the rope?', function() end)");
    defer asked.deinit();
    try expect(std.mem.indexOf(u8, asked.err, "only works inside a script") != null);
    try expectEqual(@as(usize, 0), asked.not_taken_back.len);
}
