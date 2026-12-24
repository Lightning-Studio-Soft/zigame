//! Tests for laying a time line out (`timeline_plan.zig`): time lines inside
//! time lines, tracks, and when rows are on.
const std = @import("std");
const testing = std.testing;
const file_mod = @import("timeline_file.zig");
const plan_mod = @import("timeline_plan.zig");
const timeline_eval = @import("timeline_eval.zig");

/// Time lines held in memory, read as the session's cache reads the disk.
pub const Shelf = struct {
    arena_state: std.heap.ArenaAllocator,
    files: std.StringHashMapUnmanaged(*file_mod.File) = .empty,

    pub fn init(allocator: std.mem.Allocator) Shelf {
        return .{ .arena_state = .init(allocator) };
    }

    pub fn deinit(self: *Shelf) void {
        self.arena_state.deinit();
    }

    pub fn put(self: *Shelf, path: []const u8, text: []const u8) !void {
        const arena = self.arena_state.allocator();
        var diag: file_mod.Diag = .{};
        const file = try arena.create(file_mod.File);
        file.* = file_mod.parse(arena, text, &diag) catch |err| {
            std.debug.print("{s}: {s}\n", .{ path, diag.message() });
            return err;
        };
        try self.files.put(arena, path, file);
    }

    pub fn loader(self: *Shelf) plan_mod.Loader {
        return .{ .ctx = self, .load = load };
    }

    fn load(ctx: *anyopaque, path: []const u8, diag: *file_mod.Diag) file_mod.ParseError!*const file_mod.File {
        const self: *Shelf = @ptrCast(@alignCast(ctx));
        return self.files.get(path) orelse {
            diag.set("there is no such file", .{});
            return error.InvalidField;
        };
    }

    pub fn plan(self: *Shelf, path: []const u8) !*plan_mod.Plan {
        var diag: file_mod.Diag = .{};
        return self.planOr(path, &diag);
    }

    pub fn planOr(self: *Shelf, path: []const u8, diag: *file_mod.Diag) !*plan_mod.Plan {
        return plan_mod.build(testing.allocator, self.loader(), path, self.files.get(path).?, diag);
    }
};

test "keys of one field become one track, whatever order they came in" {
    var shelf: Shelf = .init(testing.allocator);
    defer shelf.deinit();
    try shelf.put("a", "{ \"keys\": [ { \"at\": 1, \"entity\": \"Gate\", \"field\": \"Transform.position\", \"value\": [0, 1, 0] }, { \"at\": 1, \"entity\": \"Lamp\", \"field\": \"Light.intensity\", \"value\": 3 }, { \"at\": 0, \"entity\": \"Gate\", \"field\": \"Transform.position\", \"value\": [0, 0, 0] } ] }");
    const plan = try shelf.plan("a");
    defer plan.deinit();
    try testing.expectEqual(@as(usize, 2), plan.tracks.len);
    try testing.expectEqualStrings("Gate", plan.tracks[0].entity);
    try testing.expectEqualStrings("Transform", plan.tracks[0].component);
    try testing.expectEqualStrings("position", plan.tracks[0].field);
    try testing.expectEqual(@as(usize, 2), plan.tracks[0].segments[0].keys.len);
    try testing.expectEqual(@as(f64, 0), plan.tracks[0].segments[0].keys[0].at);
}

test "a time line inside another plays where it is put, at its speed, and ends there" {
    var shelf: Shelf = .init(testing.allocator);
    defer shelf.deinit();
    try shelf.put("inner",
        \\{ "length": 8,
        \\  "events": [ { "at": 0, "event": "first" }, { "at": 2, "event": "second" }, { "at": 7.5, "event": "late" } ],
        \\  "lines": [ { "at": 2, "for": 4, "text": "hello" } ],
        \\  "clips": [ { "at": 2, "entity": "Bird", "clip": "Flap", "fade": 1, "speed": 1.5 } ],
        \\  "keys": [ { "at": 2, "entity": "Bird", "field": "Transform.position", "value": [1, 0, 0] } ] }
    );
    try shelf.put("outer", "{ \"length\": 20, \"timelines\": [ { \"at\": 10, \"for\": 3, \"timeline\": \"inner\", \"speed\": 2, \"from\": 1 } ] }");
    const plan = try shelf.plan("outer");
    defer plan.deinit();
    // `first` was before where it starts, `late` after where it was cut.
    try testing.expectEqual(@as(usize, 1), plan.events.len);
    try testing.expectEqualStrings("second", plan.events[0].row.event);
    // One second into it, at twice the speed: half a second.
    try testing.expectEqual(@as(f64, 10.5), plan.events[0].on);
    try testing.expectEqual(@as(f64, 12.5), plan.lines[0].until);
    try testing.expectEqual(@as(f32, 3), plan.clips[0].row.speed);
    try testing.expectEqual(@as(f64, 0.5), plan.clips[0].row.fade);
    try testing.expectEqual(@as(f64, 10), plan.tracks[0].segments[0].on);
    try testing.expectEqual(@as(f64, 13), plan.tracks[0].segments[0].until);
    try testing.expectEqual(@as(f64, 10.5), plan.tracks[0].segments[0].keys[0].at);
    try testing.expectEqual(@as(usize, 2), plan.files.len);
}

test "a time line that does not say how long it is goes on for as long as the ones inside it" {
    var shelf: Shelf = .init(testing.allocator);
    defer shelf.deinit();
    try shelf.put("song", "{ \"events\": [ { \"at\": 2, \"event\": \"drum\" }, { \"at\": 4, \"event\": \"last\" } ] }");
    try shelf.put("verse", "{ \"timelines\": [ { \"at\": 1, \"timeline\": \"song\", \"speed\": 2 } ] }");
    try shelf.put("show", "{ \"timelines\": [ { \"at\": 2, \"timeline\": \"verse\", \"from\": 1 }, { \"at\": 0, \"timeline\": \"song\", \"for\": 1 } ] }");
    try shelf.put("cut", "{ \"length\": 1.5, \"timelines\": [ { \"timeline\": \"song\" } ] }");
    // Drums at half its time, one second in; the show starts a second into that.
    for ([_]struct { []const u8, f64, usize }{ .{ "verse", 3, 2 }, .{ "show", 4, 2 }, .{ "cut", 1.5, 0 } }) |case| {
        const plan = try shelf.plan(case[0]);
        defer plan.deinit();
        try testing.expectApproxEqAbs(case[1], plan.length, 1e-9);
        try testing.expectEqual(case[2], plan.events.len);
    }
    const plan = try shelf.plan("show");
    defer plan.deinit();
    try testing.expectApproxEqAbs(@as(f64, 3), plan.events[0].row.at, 1e-9);
}

test "one that loops is played again and again for as long as it is given" {
    var shelf: Shelf = .init(testing.allocator);
    defer shelf.deinit();
    try shelf.put("beat", "{ \"length\": 2, \"events\": [ { \"at\": 0.5, \"event\": \"beat\" } ] }");
    try shelf.put("song", "{ \"length\": 20, \"timelines\": [ { \"at\": 1, \"for\": 7, \"timeline\": \"beat\", \"loop\": true } ] }");
    const plan = try shelf.plan("song");
    defer plan.deinit();
    try testing.expectEqual(@as(usize, 4), plan.events.len);
    for (plan.events, [_]f64{ 1.5, 3.5, 5.5, 7.5 }) |event, at| try testing.expectApproxEqAbs(at, event.on, 1e-9);
}

test "while an inner time line has shots they are the picture, and the outer shot comes back" {
    var shelf: Shelf = .init(testing.allocator);
    defer shelf.deinit();
    try shelf.put("inner", "{ \"length\": 3, \"shots\": [ { \"at\": 0, \"name\": \"bird\", \"position\": [0, 1, 0] } ] }");
    try shelf.put("outer",
        \\{ "length": 20, "timelines": [ { "at": 4, "timeline": "inner" } ],
        \\  "shots": [ { "at": 0, "name": "yard", "position": [0, 5, 0] }, { "at": 10, "name": "close", "position": [0, 2, 0] } ] }
    );
    const plan = try shelf.plan("outer");
    defer plan.deinit();
    try testing.expectEqual(@as(usize, 4), plan.shots.len);
    const names = [_][]const u8{ "yard", "bird", "yard", "close" };
    const starts = [_]f64{ 0, 4, 7, 10 };
    for (plan.shots, names, starts) |shot, name, start| {
        try testing.expectEqualStrings(name, shot.row.name);
        try testing.expectEqual(start, shot.on);
    }
    // Its own clock ran on all the while: it began at 0 and takes ten seconds.
    try testing.expectEqual(@as(f64, 0), plan.shots[2].row.at);
    try testing.expectEqual(@as(f64, 10), plan.shots[2].row.seconds.?);
}

test "an inner time line has the picture for as long as it has shots, in every turn, whatever begins meanwhile" {
    var shelf: Shelf = .init(testing.allocator);
    defer shelf.deinit();
    const shot = "{{ \"at\": {d}, \"name\": \"{s}\", \"position\": [0, 1, 0], \"blend\": 0.25 }}";
    const file = "{{ \"length\": {d}, \"shots\": [ " ++ shot ++ ", " ++ shot ++ " ] }}";
    try shelf.put("blink", std.fmt.comptimePrint(file, .{ 1, 0, "left", 0.5, "right" }));
    // Its first shot comes a little later: before it the outer one is seen, in every turn.
    try shelf.put("late", std.fmt.comptimePrint(file, .{ 2, 1, "bird", 1.5, "nest" }));
    try shelf.put("outer",
        \\{ "length": 30, "timelines": [
        \\    { "at": 2, "timeline": "blink", "for": 3, "loop": true },
        \\    { "at": 10, "timeline": "late", "for": 4, "loop": true } ],
        \\  "shots": [ { "name": "yard", "position": [0, 5, 0] }, { "at": 11.25, "name": "gone", "position": [0, 5, 0] },
        \\    { "at": 11.75, "name": "close", "position": [0, 2, 0], "blend": 1 }, { "at": 20, "name": "last", "position": [0, 2, 0], "blend": 1 } ] }
    );
    const plan = try shelf.plan("outer");
    defer plan.deinit();
    var said: std.Io.Writer.Allocating = .init(testing.allocator);
    defer said.deinit();
    for (plan.shots, 0..) |*seen, index| {
        try said.writer.print("{s}{s} {d}", .{ if (index == 0) "" else ", ", seen.row.name, seen.on });
        // What comes back cuts; what begins there glides as it is written.
        if (seen.row.blend > 0) try said.writer.print(" gliding {d}", .{seen.row.blend});
        try testing.expectEqual(@as(?usize, index), timeline_eval.shotAt(plan, seen.on));
        const until = if (index + 1 < plan.shots.len) plan.shots[index + 1].on else plan.length;
        try testing.expectEqual(@as(?usize, index), timeline_eval.shotAt(plan, until - 0.01));
    }
    try testing.expectEqualStrings("yard 0, left 2 gliding 0.25, right 2.5 gliding 0.25, left 3 gliding 0.25, right 3.5 gliding 0.25, " ++
        "left 4 gliding 0.25, right 4.5 gliding 0.25, yard 5, bird 11 gliding 0.25, nest 11.5 gliding 0.25, " ++
        "close 12, bird 13 gliding 0.25, nest 13.5 gliding 0.25, close 14, last 20 gliding 1", said.written());
}

test "a time line inside itself, one too deep, a missing one and a bad field are refused by name" {
    var shelf: Shelf = .init(testing.allocator);
    defer shelf.deinit();
    try shelf.put("a", "{ \"length\": 5, \"timelines\": [ { \"timeline\": \"b\" } ] }");
    try shelf.put("b", "{ \"length\": 5, \"timelines\": [ { \"timeline\": \"a\" } ] }");
    try shelf.put("lost", "{ \"length\": 5, \"timelines\": [ { \"timeline\": \"nowhere\" } ] }");
    try shelf.put("dotless", "{ \"keys\": [ { \"at\": 1, \"entity\": \"Gate\", \"field\": \"position\", \"value\": 1 } ] }");
    try shelf.put("short", "{ \"length\": 0 }");
    try shelf.put("stuck", "{ \"length\": 5, \"timelines\": [ { \"timeline\": \"short\", \"for\": 4, \"loop\": true } ] }");
    for ([_][]const u8{ "1", "2", "3", "4", "5" }, 0..) |name, index| {
        var text: [80]u8 = undefined;
        const next = [_][]const u8{ "2", "3", "4", "5", "short" };
        try shelf.put(name, try std.fmt.bufPrint(&text, "{{ \"length\": 5, \"timelines\": [ {{ \"timeline\": \"{s}\" }} ] }}", .{next[index]}));
    }
    // The same with no length of their own, which is worked out first.
    try shelf.put("round", "{ \"timelines\": [ { \"timeline\": \"turn\" } ] }");
    try shelf.put("turn", "{ \"timelines\": [ { \"at\": 1, \"timeline\": \"round\" } ], \"events\": [ { \"at\": 3, \"event\": \"x\" } ] }");
    try shelf.put("own", "{ \"timelines\": [ { \"at\": 1, \"timeline\": \"own\" } ] }");
    try shelf.put("long", "{ \"length\": 4000 }");
    try shelf.put("longer", "{ \"timelines\": [ { \"at\": 3000, \"timeline\": \"hour\" } ] }");
    try shelf.put("hour", "{ \"events\": [ { \"at\": 3600, \"event\": \"x\" } ] }");
    for ([_][]const u8{ "f1", "f2", "f3", "f4", "f5", "f6" }, 0..) |name, index| {
        var text: [80]u8 = undefined;
        const next = [_][]const u8{ "f2", "f3", "f4", "f5", "f6", "nowhere" };
        try shelf.put(name, try std.fmt.bufPrint(&text, "{{ \"timelines\": [ {{ \"timeline\": \"{s}\" }} ] }}", .{next[index]}));
    }
    const cases = [_][2][]const u8{
        .{ "round", "turn: round plays inside itself" },
        // Where its row starts there is nothing left of it to play.
        .{ "own", "own plays inside itself" },
        .{ "long", "it is 4000 seconds long; at most 3600 are played" },
        .{ "longer", "it is 6600 seconds long; at most 3600 are played" },
        .{ "f1", "time lines go more than 5 deep inside each other (f6)" },
        .{ "a", "b: a plays inside itself" },
        .{ "lost", "nowhere: there is no such file" },
        .{ "dotless", "the key of Gate at 1.00 s sets \"position\"; a field is Component.field, like Transform.position" },
        .{ "stuck", "short is too short to loop" },
        .{ "1", "time lines go more than 5 deep inside each other (short)" },
    };
    for (cases) |case| {
        var diag: file_mod.Diag = .{};
        try testing.expectError(error.InvalidField, shelf.planOr(case[0], &diag));
        try testing.expectStringEndsWith(diag.message(), case[1][if (std.mem.findScalar(u8, case[1], ':')) |colon| colon + 2 else 0..]);
    }
}

test "every turn of one that loops counts, whatever is in it, and the row that is too many is named" {
    var shelf: Shelf = .init(testing.allocator);
    defer shelf.deinit();
    try shelf.put("blink", "{ \"length\": 0.01 }");
    try shelf.put("hour", "{ \"length\": 3600, \"timelines\": [ { \"timeline\": \"blink\", \"for\": 3600, \"loop\": true } ] }");
    // 6,000 turns, and four times that.
    try shelf.put("minute", "{ \"length\": 60, \"timelines\": [ { \"timeline\": \"blink\", \"for\": 60, \"loop\": true } ] }");
    try shelf.put("minutes",
        \\{ "timelines": [ { "timeline": "minute" }, { "at": 60, "timeline": "minute" }, { "at": 120, "timeline": "minute" }, { "at": 180, "timeline": "minute" } ] }
    );
    const cases = [_][2][]const u8{
        .{ "hour", "timelines[0]: with this one there are more than 20000 rows, every turn of one that loops counted" },
        .{ "minutes", "minute: timelines[0]: with this one there are more than 20000 rows, every turn of one that loops counted" },
    };
    for (cases) |case| {
        var diag: file_mod.Diag = .{};
        try testing.expectError(error.InvalidField, shelf.planOr(case[0], &diag));
        try testing.expectEqualStrings(case[1], diag.message());
    }
    const plan = try shelf.plan("minute");
    plan.deinit();
}

test "as many rows as a time line may have are laid out, and not one more" {
    var shelf: Shelf = .init(testing.allocator);
    defer shelf.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "{ \"length\": 10, \"shots\": [ { \"position\": [0, 1, 5], \"look_at\": \"Gate\" } ], \"events\": [");
    for (0..98) |index| try text.print(testing.allocator, "{s} {{ \"at\": {d}, \"event\": \"tick\" }}", .{ if (index == 0) "" else ",", @as(f64, @floatFromInt(index)) * 0.1 });
    try text.appendSlice(testing.allocator, " ] }");
    try shelf.put("hundred", text.items);
    // Two hundred turns of 99 rows, each a row more, less one turn: 19,900, the row that
    // plays it, and as many of its own as there is room for.
    for ([_]usize{ 99, 100 }) |own| {
        text.clearRetainingCapacity();
        try text.appendSlice(testing.allocator, "{ \"timelines\": [ { \"timeline\": \"hundred\", \"for\": 1990, \"loop\": true } ], \"events\": [");
        for (0..own) |index| try text.print(testing.allocator, "{s} {{ \"at\": {d}, \"event\": \"own\" }}", .{ if (index == 0) "" else ",", index });
        try text.appendSlice(testing.allocator, " ] }");
        try shelf.put("whole", text.items);
        var diag: file_mod.Diag = .{};
        if (own == 100) {
            try testing.expectError(error.InvalidField, shelf.planOr("whole", &diag));
            try testing.expect(std.mem.find(u8, diag.message(), "more than 20000 rows") != null);
            continue;
        }
        const plan = try shelf.planOr("whole", &diag);
        defer plan.deinit();
        try testing.expectEqual(@as(usize, 199 * 98 + 99), plan.events.len);
        try testing.expectEqual(@as(usize, 199), plan.shots.len);
        // Each knows where it is written.
        try testing.expectEqualStrings("hundred", plan.files[plan.shots[7].file]);
        const last = plan.events[plan.events.len - 1];
        try testing.expectEqualStrings("hundred", plan.files[last.file]);
        try testing.expectEqual(@as(u32, 97), last.index);
    }
}
