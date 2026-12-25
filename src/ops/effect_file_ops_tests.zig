//! Effect files through the ops, on a real project in a folder of its own.
const std = @import("std");
const test_project = @import("../project/test_project.zig");
const ops_mod = @import("ops.zig");
const effects = @import("../effects/effects.zig");
const testing = std.testing;

pub const Fixture = struct {
    tmp: testing.TmpDir,
    root: []u8,
    session: *ops_mod.Session,

    pub fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(testing.io, &buffer);
        const root = try std.fs.path.join(testing.allocator, &.{ buffer[0..length], "game" });
        errdefer testing.allocator.free(root);
        try test_project.createWithGit(root, "empty", "Effects");
        const session = try ops_mod.Session.open(testing.allocator, testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    pub fn deinit(self: *Fixture) void {
        self.session.deinit();
        testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    pub fn write(self: *Fixture, path: []const u8, text: []const u8) !void {
        try self.session.project.writeFile(path, text);
    }
};

test "effects: a sentence becomes a file of the project, one checkpoint, playable at once" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    const made = try ops.makeEffect(testing.allocator, .{ .words = "a small blue fire without sparks" });
    defer made.deinit();
    try testing.expectEqualStrings("", made.refused);
    try testing.expectEqualStrings("small_blue_fire", made.name);
    try testing.expectEqualStrings("effects/small_blue_fire.effect.json", made.path);
    try testing.expectEqualStrings("fire", made.like);
    try testing.expect(made.commit.len > 0);
    // Nothing to draw with: no strip, and no complaint about it.
    try testing.expectEqualStrings("", made.strip);
    try testing.expect(fixture.session.effects.play(&.{ .name = "small_blue_fire" }) != null);
    // The same sentence again is another file, never the first one lost.
    const again = try ops.makeEffect(testing.allocator, .{ .words = "a small blue fire without sparks" });
    defer again.deinit();
    try testing.expectEqualStrings("small_blue_fire_2", again.name);
}

test "effects: the same sentence makes the same effect again, from the ready one and not from what it made before" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    const words = "heavy rain that splashes on the ground";
    const first = try ops.makeEffect(testing.allocator, .{ .words = words, .name = "rain" });
    defer first.deinit();
    try testing.expectEqualStrings("", first.refused);
    const once = try fixture.session.project.readFile(testing.allocator, first.path, 1 << 20);
    defer testing.allocator.free(once);
    const again = try ops.makeEffect(testing.allocator, .{ .words = words, .name = "rain", .replace = true });
    defer again.deinit();
    const twice = try fixture.session.project.readFile(testing.allocator, again.path, 1 << 20);
    defer testing.allocator.free(twice);
    try testing.expectEqualStrings(once, twice);
    // Named with `like`, the project's own is what it starts from.
    const harder = try ops.makeEffect(testing.allocator, .{ .words = words, .like = "rain", .name = "downpour" });
    defer harder.deinit();
    const third = try fixture.session.project.readFile(testing.allocator, harder.path, 1 << 20);
    defer testing.allocator.free(third);
    try testing.expect(!std.mem.eql(u8, once, third));
}

test "effects: a name that is taken, a sentence nothing is near to and a broken file are refused in words" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    const first = try ops.makeEffect(testing.allocator, .{ .name = "camp", .like = "fire" });
    defer first.deinit();
    try testing.expectEqualStrings("", first.refused);
    const taken = try ops.makeEffect(testing.allocator, .{ .name = "camp", .like = "fire" });
    defer taken.deinit();
    try testing.expect(std.mem.find(u8, taken.refused, "is there already") != null);
    const over = try ops.makeEffect(testing.allocator, .{ .name = "camp", .like = "fire", .settings = "size=3", .replace = true });
    defer over.deinit();
    try testing.expect(over.replaced);
    const nothing = try ops.makeEffect(testing.allocator, .{ .words = "the quarterly report" });
    defer nothing.deinit();
    try testing.expect(std.mem.find(u8, nothing.refused, "none of the ready effects") != null);
    const broken = try ops.makeEffect(testing.allocator, .{ .name = "odd", .json = "{\"emitters\": [{\"name\": \"a\", \"sise\": 2}]}" });
    defer broken.deinit();
    try testing.expect(std.mem.find(u8, broken.refused, "did you mean `size`") != null);
    try testing.expect(!fixture.session.project.exists("effects/odd.effect.json"));
    const outside = try ops.makeEffect(testing.allocator, .{ .name = "../odd", .like = "fire" });
    defer outside.deinit();
    try testing.expect(outside.refused.len > 0);
    // Windows makes no file of these, wherever this one is made.
    for ([_][]const u8{ "con", "magic/Aux", "lpt1/spark" }) |name| {
        const kept = try ops.makeEffect(testing.allocator, .{ .name = name, .like = "fire" });
        defer kept.deinit();
        try testing.expect(std.mem.find(u8, kept.refused, "Windows keeps for itself") != null);
        try testing.expectEqualStrings("", kept.path);
    }
    const setting = try ops.makeEffect(testing.allocator, .{ .name = "wet", .like = "fire", .settings = "wetness=2" });
    defer setting.deinit();
    try testing.expect(std.mem.find(u8, setting.refused, "wetness") != null);
}

test "effects: the list has the project's own and the ready ones, and says what is wrong with a broken file" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write("effects/fire.effect.json", "{\"about\": \"My own fire.\", \"emitters\": [{\"name\": \"a\", \"rate\": 10}]}");
    try fixture.write("effects/broken.effect.json", "{\"emitters\": 3}");
    const ops = fixture.session.ops();
    const report = try ops.effects(testing.allocator, .{});
    defer report.deinit();
    try testing.expectEqual(effects.ready.all.len + 1, report.rows.len);
    var own: usize = 0;
    for (report.rows) |*row| {
        if (std.mem.eql(u8, row.name, "fire")) {
            own += 1;
            try testing.expectEqualStrings("My own fire.", row.about);
            try testing.expectEqualStrings("effects/fire.effect.json", row.file);
        }
        if (std.mem.eql(u8, row.name, "broken")) try testing.expect(row.problem.len > 0) else try testing.expectEqualStrings("", row.problem);
    }
    try testing.expectEqual(@as(usize, 1), own);
    const one = try ops.effects(testing.allocator, .{ .name = "effects/fire.effect.json" });
    defer one.deinit();
    try testing.expectEqual(@as(usize, 1), one.rows.len);
    try testing.expect(std.mem.find(u8, one.text, "\"about\": \"My own fire.\"") != null);
    const none = try ops.effects(testing.allocator, .{ .name = "fier" });
    defer none.deinit();
    try testing.expect(std.mem.find(u8, none.refused, "did you mean `fire`") != null);
}

test "effects: a name out of a sentence is never that of a ready effect, and one that was given says it stands in front" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    for ([_][2][]const u8{
        .{ "a fire with no smoke", "fire_2" },
        .{ "an explosion with no smoke", "explosion_2" },
        .{ "a portal", "portal_2" },
        .{ "dust", "dust_2" },
        .{ "a fire with no smoke", "fire_3" },
    }) |wanted| {
        const made = try ops.makeEffect(testing.allocator, .{ .words = wanted[0], .checkpoint = false });
        defer made.deinit();
        try testing.expectEqualStrings("", made.refused);
        try testing.expectEqualStrings(wanted[1], made.name);
        try testing.expect(!made.instead_of_ready);
        try testing.expect(effects.ready.find(made.name) == null);
    }
    // Who gives the name means it, and is told what it does.
    const own = try ops.makeEffect(testing.allocator, .{ .words = "a fire with no smoke", .name = "fire", .checkpoint = false });
    defer own.deinit();
    try testing.expectEqualStrings("effects/fire.effect.json", own.path);
    try testing.expect(own.instead_of_ready and !own.replaced);
    // Once it is the project's own, writing over it changes nobody's fire.
    const again = try ops.makeEffect(testing.allocator, .{ .words = "a fire with no smoke", .name = "fire", .replace = true, .checkpoint = false });
    defer again.deinit();
    try testing.expect(!again.instead_of_ready and again.replaced);
}

test "effects: a name may be written as its path, and is one folder deep all the same" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    for ([_][2][]const u8{
        .{ "effects/twice", "effects/twice.effect.json" },
        .{ "effects/traps/spikes.effect.json", "effects/traps/spikes.effect.json" },
        .{ "boss/slam", "effects/boss/slam.effect.json" },
    }) |wanted| {
        const made = try ops.makeEffect(testing.allocator, .{ .name = wanted[0], .like = "fire", .checkpoint = false });
        defer made.deinit();
        try testing.expectEqualStrings("", made.refused);
        try testing.expectEqualStrings(wanted[1], made.path);
        try testing.expect(fixture.session.project.exists(wanted[1]));
    }
    const shown = try ops.effects(testing.allocator, .{ .name = "effects/twice" });
    defer shown.deinit();
    try testing.expectEqualStrings("twice", shown.rows[0].name);
}

test "effects: a sentence with one slip in it is asked back with the word that is near" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const refused = try fixture.session.ops().makeEffect(testing.allocator, .{ .words = "a small explosoin" });
    defer refused.deinit();
    try testing.expect(std.mem.find(u8, refused.refused, "(did you mean `explosion`?)") != null);
}

test "effects: the list says how long one is seen, with all that its particles play" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write("effects/bits.effect.json", "{\"length\": 0.1, \"emitters\": [{\"name\": \"bits\", \"burst\": 9, \"life\": 1.4}]}");
    try fixture.write("effects/quick.effect.json", "{\"length\": 0.1, \"speed\": 2, \"emitters\": [{\"name\": \"bits\", \"burst\": 9, \"life\": 1.4}]}");
    try fixture.write("effects/glow.effect.json", "{\"length\": 2, \"loop\": true, \"emitters\": [{\"name\": \"motes\", \"rate\": 9, \"life\": 1.4}]}");
    try fixture.write("effects/chain.effect.json", "{\"length\": 0.1, \"emitters\": [{\"name\": \"seeds\", \"burst\": 9, \"life\": 1, \"plays\": {\"effect\": \"bits\", \"on\": \"death\"}}]}");
    const ops = fixture.session.ops();
    for ([_]struct { []const u8, f32 }{ .{ "bits", 1.5 }, .{ "quick", 0.75 }, .{ "glow", 2 }, .{ "chain", 2.6 } }) |wanted| {
        const report = try ops.effects(testing.allocator, .{ .name = wanted[0] });
        defer report.deinit();
        errdefer std.debug.print("{s} is seen for {d} s\n", .{ wanted[0], report.rows[0].seconds });
        try testing.expectApproxEqAbs(wanted[1], report.rows[0].seconds, 0.15);
    }
    // A flash of an explosion is over at once, and its smoke is not.
    for ([_][]const u8{ "explosion", "dust", "splash", "pickup" }) |name| {
        const report = try ops.effects(testing.allocator, .{ .name = name });
        defer report.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var why: effects.format.Diag = .{};
        const ready = try effects.format.parse(arena.allocator(), effects.ready.find(name).?.text, &why);
        try testing.expect(report.rows[0].seconds > ready.length / ready.speed);
    }
}

test "effects: what is wrong with a file is said as `zigame check` says it, of all of them and of one" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write("effects/broken.effect.json", "{\n \"length\": 1,\n \"emitters\": [\n  {\"name\": \"a\" \"rate\": 10}\n ]\n}");
    const no_picture = "{\"length\": 1, \"emitters\": [{\"name\": \"a\", \"rate\": 10, \"sprite\": \"assets/none.png\"}]}";
    try fixture.write("effects/bare.effect.json", no_picture);
    try fixture.write("effects/good.effect.json", "{\"length\": 1, \"emitters\": [{\"name\": \"a\", \"rate\": 10}]}");
    const ops = fixture.session.ops();
    const all = try ops.effects(testing.allocator, .{ .check = true });
    defer all.deinit();
    try testing.expectEqual(@as(usize, 2), all.findings.len);
    try testing.expectEqualStrings("effects/bare.effect.json", all.findings[0].path.?);
    try testing.expectEqualStrings("a: sprite \"assets/none.png\" does not exist", all.findings[0].message);
    try testing.expectEqualStrings("effects/broken.effect.json", all.findings[1].path.?);
    try testing.expectEqual(@as(?u32, 4), all.findings[1].line);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try ops.check(arena.allocator());
    for (all.findings) |*finding| {
        for (result.diagnostics) |*other| {
            if (std.mem.eql(u8, finding.message, other.message) and std.mem.eql(u8, finding.path.?, other.path orelse "")) break;
        } else return error.TestExpectedInCheckToo;
    }
    // One of them alone, the broken one too: it is there, and it is wrong.
    for ([_][]const u8{ "good", "bare", "broken" }, [_]usize{ 0, 1, 1 }) |name, count| {
        const one = try ops.effects(testing.allocator, .{ .name = name, .check = true });
        defer one.deinit();
        try testing.expectEqualStrings("", one.refused);
        try testing.expectEqual(count, one.findings.len);
    }
    // Nobody asked: nothing is opened, and a broken file is refused with why.
    const unasked = try ops.effects(testing.allocator, .{ .name = "broken" });
    defer unasked.deinit();
    try testing.expect(std.mem.find(u8, unasked.refused, "line 4, column 16") != null);
    // Whoever writes a file with such a mistake in it is told in the answer.
    const made = try ops.makeEffect(testing.allocator, .{ .name = "empty_looking", .json = no_picture });
    defer made.deinit();
    try testing.expectEqualStrings("", made.refused);
    try testing.expectEqual(@as(usize, 1), made.notes.len);
    try testing.expectEqualStrings("a: sprite \"assets/none.png\" does not exist", made.notes[0]);
}

test "effects: a strip and a sheet want something to draw with, and say so" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    const strip = try ops.effectStrip(testing.allocator, .{ .name = "fire" });
    defer strip.deinit();
    try testing.expect(strip.refused.len > 0);
    const baked = try ops.bakeEffect(testing.allocator, .{ .name = "fire" });
    defer baked.deinit();
    try testing.expect(baked.refused.len > 0);
}
