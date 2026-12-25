//! What a level may make or play later has its effects read while it loads.
const std = @import("std");
const Files = @import("ahead_files.zig").Files;
const ahead = @import("ahead.zig");
const Library = @import("library.zig").Library;

const testing = std.testing;
const allocator = testing.allocator;

/// A project of a few files, and one look through it.
const Folder = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    library: Library,
    looked: Files,

    fn init(folder: *Folder, given: []const [2][]const u8) !void {
        folder.tmp = testing.tmpDir(.{});
        errdefer folder.tmp.cleanup();
        for (given) |file| {
            try folder.tmp.dir.createDirPath(testing.io, std.fs.path.dirname(file[0]).?);
            try folder.tmp.dir.writeFile(testing.io, .{ .sub_path = file[0], .data = file[1] });
        }
        folder.root = try folder.tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
        folder.library = .init(allocator, folder.root);
        folder.looked = .init(&folder.library);
    }

    fn deinit(self: *Folder) void {
        self.library.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// `wanted` are read, and nothing is told of what is not there.
    fn expectRead(self: *Folder, wanted: []const []const u8) !void {
        errdefer {
            var names = self.library.entries.keyIterator();
            while (names.next()) |name| std.debug.print("read: {s}\n", .{name.*});
        }
        for (wanted) |name| {
            errdefer std.debug.print("{s} is not read\n", .{name});
            try testing.expect(self.library.entries.contains(name));
        }
        try testing.expectEqual(0, self.library.failed.count());
    }
};

const game = [_][2][]const u8{
    .{
        "prefabs/bullet.json",
        \\{"zigame_scene": 1, "entities": [
        \\  {"id": 0, "name": "Bullet", "components": {"Transform": {}, "Effect": {"effect": "fireball"},
        \\    "Trigger": {"reactions": [{"on": "enter", "do": "cue", "target": "hit"}, {"on": "enter", "do": "play_effect", "target": "dust"}]}}},
        \\  {"id": 1, "name": "Case", "parent": 0, "prefab": "prefabs/case.json"}]}
        ,
    },
    // It names the first again, and one that is not there.
    .{
        "prefabs/case.json",
        \\{"entities": [{"id": 0, "components": {"Effect": {"effect": "smoke"}, "Spawner": {"prefab_path": "prefabs/bullet.json"}, "Shooter": {"prefab_path": "prefabs/gone.json"}}}]}
    },
    .{ "prefabs/broken.json", "{\"entities\": [" },
    .{ "cues/hit.cue.json", "{\"effect\": \"hit_metal\", \"sound\": \"assets/hit.wav\"}" },
    .{ "cues/boom.cue.json", "{\"effect\": \"prefabs/boom.json\"}" },
    .{ "prefabs/boom.json", "{\"entities\": [{\"id\": 0, \"components\": {\"Effect\": {\"effect\": \"explosion\"}}}]}" },
    .{ "prefabs/mage.json", "{\"entities\": [{\"id\": 0, \"components\": {\"Script\": {\"path\": \"scripts/mage.lua\"}, \"AnimationStates\": {\"machine\": \"assets/mage.states.json\"}}}]}" },
    .{ "scripts/mage.lua", "function on_start(self) zigame.effects.play(\"heal\", self) end" },
    .{ "assets/mage.states.json", "{\"events\": [{\"state\": \"Land\", \"name\": \"effect:nova\"}]}" },
};

test "effects: what a prefab plays, and what it makes and plays in turn, is read with it" {
    var folder: Folder = undefined;
    try folder.init(&game);
    defer folder.deinit();
    folder.looked.expectText("prefabs/bullet.json");
    try folder.expectRead(&.{ "fireball", "dust", "smoke", "hit_metal" });
    try testing.expect(!folder.library.entries.contains("explosion"));
    // Its script, and what its moves play.
    folder.looked.expectText("prefabs/mage.json");
    try folder.expectRead(&.{ "heal", "nova" });
    // What does not read, is not there or is no such file is told when it is used.
    for ([_][]const u8{ "prefabs/broken.json", "prefabs/gone.json", "assets/bullet.glb", "", "../prefabs/bullet.json", "/prefabs/x.json", "box" }) |name| folder.looked.expectText(name);
    try folder.expectRead(&.{});
}

test "effects: what a script makes or cues by a name written there is read before it does" {
    var folder: Folder = undefined;
    try folder.init(&game);
    defer folder.deinit();
    folder.looked.expectScript("scripts/gun.lua",
        \\function on_update(self)
        \\  zigame.world.spawn_prefab('prefabs/case.json', at)
        \\  zigame.cue("boom", { at = at })
        \\  zigame.cue(self.state.cue)
        \\  zigame.world.spawn_prefab("prefabs/" .. self.state.kind .. ".json", at)
        \\  zigame.cue("no end
    );
    try folder.expectRead(&.{ "smoke", "explosion", "fireball" });
}

test "effects: a script and what it names are looked through once in a level, and again when one of them is another" {
    const plain = "{\"entities\": [{\"id\": 0, \"components\": {\"Transform\": {\"position\": [1, 2, 3]}}}]}";
    const bullet = "local blast = \"prefabs/blast.json\"";
    var folder: Folder = undefined;
    try folder.init(&.{ .{ "prefabs/blast.json", plain }, .{ "scripts/bullet.lua", bullet } });
    defer folder.deinit();
    const library = &folder.library;
    // The level's own look comes to it by the gun; then a hundred bullets begin.
    folder.looked.expectText("scripts/bullet.lua");
    try testing.expectEqual(2, library.looked_into);
    for (0..100) |_| ahead.expectIn(library, "scripts/bullet.lua", bullet);
    try testing.expectEqual(2, library.looked_into);
    try testing.expectEqual(0, library.entries.count());
    // The blast is saved anew.
    try folder.tmp.dir.writeFile(testing.io, .{ .sub_path = "prefabs/blast.json", .data = "[\"effect:nova\"]" });
    ahead.expectIn(library, "scripts/bullet.lua", bullet);
    try testing.expect(!library.entries.contains("nova"));
    library.forgetLooked();
    for (0..100) |_| ahead.expectIn(library, "scripts/bullet.lua", bullet);
    try testing.expectEqual(3, library.looked_into);
    try folder.expectRead(&.{"nova"});
}

test "effects: a script that was found so deep that what it names was left out is looked through when it runs" {
    var folder: Folder = undefined;
    try folder.init(&.{
        .{ "prefabs/0.json", "[\"prefabs/1.json\"]" },
        .{ "prefabs/1.json", "[\"prefabs/2.json\"]" },
        .{ "prefabs/2.json", "[\"prefabs/3.json\"]" },
        .{ "prefabs/3.json", "[\"scripts/deep.lua\"]" },
        .{ "scripts/deep.lua", "spawn(\"prefabs/last.json\")" },
        .{ "prefabs/last.json", "[\"effect:nova\"]" },
    });
    defer folder.deinit();
    folder.looked.expectText("prefabs/0.json");
    try folder.expectRead(&.{});
    try testing.expectEqual(0, folder.library.entries.count());
    for (0..3) |_| ahead.expectIn(&folder.library, "scripts/deep.lua", "spawn(\"prefabs/last.json\")");
    try folder.expectRead(&.{"nova"});
    try testing.expectEqual(6, folder.library.looked_into);
}

test "effects: a file that never ends, or files that follow each other for ever, keep no level waiting" {
    const word = "\"prefab\"";
    const nested = try allocator.alloc(u8, 200_000 + word.len);
    defer allocator.free(nested);
    @memset(nested[0..100_000], '[');
    @memcpy(nested[100_000..][0..word.len], word);
    @memset(nested[100_000 + word.len ..], ']');
    const long = try allocator.alloc(u8, (1 << 20) + 1);
    defer allocator.free(long);
    @memset(long, ' ');
    var chain: [8][2][]const u8 = undefined;
    var texts: [chain.len][2][40]u8 = undefined;
    for (&chain, &texts, 0..) |*file, *text, number| file.* = .{
        try std.fmt.bufPrint(&text[0], "prefabs/{d}.json", .{number}),
        try std.fmt.bufPrint(&text[1], "[\"prefabs/{d}.json\", \"effect:{s}\"]", .{ number + 1, if (number == 7) "dust" else "" }),
    };
    var folder: Folder = undefined;
    try folder.init(&(chain ++ [_][2][]const u8{ .{ "prefabs/nested.json", nested }, .{ "prefabs/long.json", long } }));
    defer folder.deinit();
    for ([_][]const u8{ "prefabs/nested.json", "prefabs/long.json", "prefabs/0.json" }) |name| folder.looked.expectText(name);
    try testing.expectEqual(0, folder.library.entries.count());
    // Five of the eight, and the two others.
    try testing.expectEqual(7, folder.library.looked.count());
}
