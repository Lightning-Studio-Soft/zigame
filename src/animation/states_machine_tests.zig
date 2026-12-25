//! A machine file: read by the component walker, with its errors in the scene
//! loader's words, and written back the same.
const std = @import("std");
const machine_mod = @import("states_machine.zig");
const hero_json = @import("states_tests.zig").hero_json;

const testing = std.testing;

test "states machine: a machine file reads into its parameters, states, transitions and events" {
    var machine: machine_mod.Machine = .{};
    var diag: machine_mod.Diag = .{};
    try machine_mod.parse(testing.allocator, hero_json, &machine, &diag);
    try testing.expectEqual(@as(usize, 4), machine.parameterList().len);
    try testing.expectEqual(machine_mod.ParameterKind.trigger, machine.findParameter("jump").?.kind);
    try testing.expectEqual(@as(f32, 1), machine.findParameter("grounded").?.value);
    try testing.expectEqual(@as(usize, 6), machine.stateList().len);
    const run = machine.findState("Run").?;
    try testing.expectEqualStrings("Walk", run.getClip());
    try testing.expectEqual(@as(f32, 2), run.speed);
    try testing.expect(!machine.findState("Jump").?.loop);
    try testing.expectEqualStrings("Arms", machine.findState("Attack").?.getLayer());
    try testing.expectEqualStrings("Idle", machine.firstStateOf("").?.getName());
    try testing.expectEqualStrings("Rest", machine.firstStateOf("Arms").?.getName());
    try testing.expect(machine.firstStateOf("Legs") == null);
    var names: [9][]const u8 = undefined;
    const layers = machine.layerNames(&names);
    try testing.expectEqual(@as(usize, 2), layers.len);
    try testing.expectEqualStrings("", layers[0]);
    try testing.expectEqualStrings("Arms", layers[1]);
    try testing.expectEqual(@as(usize, 8), machine.transitionList().len);
    try testing.expect(machine.transitionList()[4].fromAny());
    try testing.expectEqualStrings("jump, grounded", machine.transitionList()[4].getWhen());
    try testing.expectEqual(@as(f32, 0.15), machine.transitionList()[2].fade);
    try testing.expectEqual(@as(usize, 3), machine.eventList().len);
    try testing.expectEqual(@as(f32, 0.5), machine.eventList()[0].time);
}

test "states machine: a wrong key or value is named, as a scene's would be" {
    var machine: machine_mod.Machine = .{};
    var diag: machine_mod.Diag = .{};
    try testing.expectError(error.InvalidField, machine_mod.parse(testing.allocator, "{\"state\": []}", &machine, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "\"state\"") != null);
    try testing.expectError(error.InvalidField, machine_mod.parse(testing.allocator, "{\"parameters\": [{\"name\": \"x\", \"kind\": \"number\"}]}", &machine, &diag));
    try testing.expect(diag.message().len > 0);
    try testing.expectError(error.InvalidJson, machine_mod.parse(testing.allocator, "[1, 2]", &machine, &diag));
    try testing.expectError(error.InvalidJson, machine_mod.parse(testing.allocator, "{ not json", &machine, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "JSON") != null);
}

test "states machine: a machine written out reads back the same" {
    var machine: machine_mod.Machine = .{};
    var diag: machine_mod.Diag = .{};
    try machine_mod.parse(testing.allocator, hero_json, &machine, &diag);
    const text = try machine_mod.encode(testing.allocator, &machine);
    defer testing.allocator.free(text);
    var again: machine_mod.Machine = .{};
    try machine_mod.parse(testing.allocator, text, &again, &diag);
    try testing.expectEqualSlices(u8, std.mem.asBytes(&machine), std.mem.asBytes(&again));
}

/// A machine of one state whose first event is called `name`. Caller frees.
fn withEvent(name: []const u8) ![]u8 {
    return std.fmt.allocPrint(testing.allocator,
        \\{{"states": [{{"name": "Idle", "clip": "Stand"}}], "events": [{{"state": "Idle", "time": 0.25, "name": "{s}"}}, {{"state": "Idle", "time": 0.5, "name": "step"}}]}}
    , .{name});
}

test "states machine: an event's name has room for an effect and the bone it moves with" {
    const letters: [95]u8 = @splat('m');
    for ([_][]const u8{ "hit", "effect:magic/slash@mixamorig:RightHand", &letters }) |name| {
        const text = try withEvent(name);
        defer testing.allocator.free(text);
        var machine: machine_mod.Machine = .{};
        var diag: machine_mod.Diag = .{};
        try machine_mod.parse(testing.allocator, text, &machine, &diag);
        try testing.expectEqual(@as(usize, 2), machine.eventList().len);
        try testing.expectEqualStrings(name, machine.eventList()[0].getName());
        try testing.expectEqual(@as(usize, 0), diag.left_out.count);
    }
}

test "states machine: an event with too long a name is left out by its number, and the rest is read" {
    const letters: [120]u8 = @splat('m');
    for ([_]usize{ 96, 120 }, [_][]const u8{ "", "..." }) |count, more| {
        const text = try withEvent(letters[0..count]);
        defer testing.allocator.free(text);
        var machine: machine_mod.Machine = .{};
        var diag: machine_mod.Diag = .{};
        try machine_mod.parse(testing.allocator, text, &machine, &diag);
        try testing.expectEqualStrings("Idle", machine.firstStateOf("").?.getName());
        try testing.expectEqual(@as(usize, 1), machine.eventList().len);
        try testing.expectEqualStrings("step", machine.eventList()[0].getName());
        const wanted = try std.fmt.allocPrint(testing.allocator, "event 1 (\"{s}{s}\") is left out: its name is {d} letters long, and the most is 95", .{ letters[0..96], more, count });
        defer testing.allocator.free(wanted);
        try testing.expectFmt(wanted, "{f}", .{&diag.left_out});
        // The next machine that reads through it starts from nothing.
        try machine_mod.parse(testing.allocator, hero_json, &machine, &diag);
        try testing.expectEqual(@as(usize, 0), diag.left_out.count);
        try testing.expectEqual(@as(usize, 3), machine.eventList().len);
    }
}

test "states machine: what is said of a name that is left out never ends in half a letter" {
    // One byte, then letters of two each: the 96th byte is the first half of one.
    const text = try withEvent("m" ++ "é" ++ "éééééééééé" ++ "éééééééééé" ++ "éééééééééé" ++ "éééééééééé" ++ "éééééééééé" ++ "éééééééééé");
    defer testing.allocator.free(text);
    var machine: machine_mod.Machine = .{};
    var diag: machine_mod.Diag = .{};
    try machine_mod.parse(testing.allocator, text, &machine, &diag);
    try testing.expectEqual(@as(usize, 1), diag.left_out.count);
    try testing.expectEqual(@as(usize, 95), diag.left_out.begins_len);
    try testing.expect(std.unicode.utf8ValidateSlice(diag.left_out.begins[0..diag.left_out.begins_len]));
}
