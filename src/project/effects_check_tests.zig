//! `zigame check` on effects, through the real `validateProject`: a good file
//! raises nothing; a file that does not read (with the line it breaks off in),
//! a picture that will not open, a model or a sound that is not there, an
//! effect nobody made and a setting its file does not have are each named,
//! with the nearest real one.
const std = @import("std");
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const effects = @import("../effects/effects.zig");
const claimed = @import("../effects/picture_files_tests.zig").claimed;
const png = @import("../image/png.zig");

const Project = project_mod.Project;
const allocator = std.testing.allocator;

const File = struct { path: []const u8, text: []const u8 };

/// Every message that speaks of an effect, one a line, for a project with
/// `files` whose scene has one entity, Torch, with `effect` (the JSON of its
/// `Effect`; empty has none) and `rows` (its `Trigger`'s reactions).
fn said(files: []const File, effect: []const u8, rows: []const u8) ![]u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    const root = try std.fs.path.join(allocator, &.{ base, "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    for (files) |file| try project.writeFile(file.path, file.text);
    const scene = try std.fmt.allocPrint(allocator,
        \\{{"zigame_scene": 1, "entities": [{{"id": 0, "name": "Camera", "components": {{"Transform": {{}}, "Camera": {{}}}}}},
        \\{{"id": 1, "name": "Torch", "components": {{"Transform": {{}}{s}{s}, "Trigger": {{"reactions": [{s}]}}}}}}]}}
    , .{ if (effect.len > 0) ", \"Effect\": " else "", effect, rows });
    defer allocator.free(scene);
    try project.writeFile("scenes/main.json", scene);
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const found = try validate.validateProject(allocator, &project, &registry);
    defer validate.freeDiagnostics(allocator, found);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    for (found) |diagnostic| {
        const about_file = if (diagnostic.path) |path| std.mem.startsWith(u8, path, "effects/") else false;
        if (!about_file and std.mem.find(u8, diagnostic.message, "ffect") == null and std.mem.find(u8, diagnostic.message, "setting") == null) continue;
        out.writer.print("{s} {s}", .{ @tagName(diagnostic.severity), diagnostic.path orelse "" }) catch return error.OutOfMemory;
        if (diagnostic.line) |line| out.writer.print(" line {d}", .{line}) catch return error.OutOfMemory;
        out.writer.print(": {s}\n", .{diagnostic.message}) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

fn expectSaid(files: []const File, effect: []const u8, rows: []const u8, wanted: []const u8) !void {
    const text = try said(files, effect, rows);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(wanted, text);
}

const good: File = .{ .path = "effects/torch.effect.json", .text =
    \\{"length": 1, "loop": true, "settings": [{"name": "density", "number": 1, "drives": ["flames.rate"]}],
    \\ "emitters": [{"name": "flames", "rate": 10, "sprite": "fire"}],
    \\ "sounds": [{"name": "whoosh", "clip": "made:explosion"}]}
};

test "effects: check has nothing to say about effects that play" {
    try expectSaid(&.{good}, "{\"effect\":\"torch\",\"settings\":[{\"name\":\"density\",\"value\":2}]}", "", "");
    // The ready set needs no file.
    try expectSaid(&.{}, "{\"effect\":\"fire\"}", "", "");
}

test "effects: check names an effect that is not there, and the nearest that is" {
    try expectSaid(&.{good}, "{\"effect\":\"troch\"}", "", "err scenes/main.json: Torch: Effect plays \"troch\", and there is no such effect; did you mean \"torch\"?\n");
    try expectSaid(&.{}, "{\"effect\":\"zzz\"}", "", "err scenes/main.json: Torch: Effect plays \"zzz\", and there is no effects/zzz.effect.json and no ready effect of that name\n");
    try expectSaid(&.{}, "{}", "", "err scenes/main.json: Torch: Effect plays nothing: set effect to a name (fire is effects/fire.effect.json, or the ready one)\n");
}

test "effects: check warns of a setting the file does not have" {
    try expectSaid(&.{good}, "{\"effect\":\"torch\",\"strength\":2,\"settings\":[{\"name\":\"densty\",\"value\":2}]}", "",
        \\warn scenes/main.json: Torch: Effect sets strength, and torch has no such setting
        \\warn scenes/main.json: Torch: torch has no setting called "densty"; did you mean "density"?
        \\
    );
}

test "effects: check reads every file, and what each one names" {
    try expectSaid(&.{
        .{ .path = "effects/broken.effect.json", .text = "{\"length\": 1, \"emiters\": []}" },
        .{ .path = "effects/magic/names.effect.json", .text =
        \\{"length": 1,
        \\ "emitters": [{"name": "a", "rate": 1, "sprite": "smok"}, {"name": "b", "rate": 1, "sprite": "assets/spark.png"},
        \\              {"name": "c", "rate": 1, "draw": "mesh", "mesh": "assets/rock.glb"}, {"name": "d", "rate": 1, "draw": "mesh", "mesh": "cube"}],
        \\ "sounds": [{"name": "e", "clip": "made:explosio"}, {"name": "f", "clip": "assets/boom.wav"}]}
        },
    }, "", "",
        \\err effects/broken.effect.json: there is no `emiters`; did you mean `emitters`?
        \\err effects/magic/names.effect.json: a: sprite "smok" is no built-in picture; did you mean "smoke"?
        \\err effects/magic/names.effect.json: b: sprite "assets/spark.png" does not exist
        \\err effects/magic/names.effect.json: c: mesh "assets/rock.glb" does not exist
        \\err effects/magic/names.effect.json: e: the engine makes no sound called "explosio"; did you mean "explosion"?
        \\err effects/magic/names.effect.json: f: clip "assets/boom.wav" does not exist
        \\
    );
}

test "effects: check warns of a file Windows cannot have" {
    // (A test's folder on Windows cannot have it either.)
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    try expectSaid(&.{
        .{ .path = "effects/con.effect.json", .text = good.text },
        .{ .path = "effects/contact.effect.json", .text = good.text },
    }, "", "", "warn effects/con.effect.json: Windows keeps the name \"con\" for itself: no file can be called so there, and the effect is missing on every Windows computer\n");
}

test "effects: check names the line, the column and the mistake where a file breaks off" {
    try expectSaid(&.{
        good,
        .{ .path = "effects/broken.effect.json", .text =
        \\{
        \\  "length": 1,
        \\  "emitters": [
        \\    {"name": "a", "rate": 10},
        \\    {"name": "b" "rate": 10}
        \\  ]
        \\}
        },
    }, "", "", "err effects/broken.effect.json line 5: not valid JSON at line 5, column 18: a comma or a colon is missing before it\n");
}

test "effects: check opens every picture an effect names, and tells of each once" {
    const vast = try claimed(16_000, 16_000);
    defer allocator.free(vast);
    const wide = try png.encodeRgba(allocator, 2049, 1, &@as([2049 * 4]u8, @splat(200)));
    defer allocator.free(wide);
    const enough = try png.encodeRgba(allocator, 2048, 1, &@as([2048 * 4]u8, @splat(200)));
    defer allocator.free(enough);
    try expectSaid(&.{
        .{ .path = "assets/torn.png", .text = "this is no picture" },
        .{ .path = "assets/short.png", .text = enough[0 .. enough.len / 2] },
        .{ .path = "assets/vast.png", .text = vast },
        .{ .path = "assets/wide.png", .text = wide },
        .{ .path = "assets/enough.png", .text = enough },
        .{ .path = "effects/a.effect.json", .text =
        \\{"length": 1, "emitters": [{"name": "a", "rate": 1, "sprite": "assets/torn.png"}, {"name": "b", "rate": 1, "sprite": "assets/vast.png"},
        \\ {"name": "c", "rate": 1, "sprite": "assets/wide.png"}, {"name": "d", "rate": 1, "sprite": "assets/enough.png", "normal": "assets/torn.png"},
        \\ {"name": "e", "rate": 1, "sprite": "assets/wide.png", "normal": "assets/short.png"}]}
        },
        .{ .path = "effects/b.effect.json", .text =
        \\{"length": 1, "decals": [{"name": "mark", "sprite": "assets/torn.png"}], "beams": [{"name": "ray", "sprite": "assets/vast.png"}]}
        },
    }, "", "",
        \\err effects/a.effect.json: a: sprite "assets/torn.png" is not a PNG or JPEG file
        \\err effects/a.effect.json: b: sprite "assets/vast.png" is more than 8192 pixels a side
        \\warn effects/a.effect.json: c: sprite "assets/wide.png" is 2049 x 1 pixels, and an effect shows 1024 a side at most: a smaller one looks the same and loads faster
        \\err effects/a.effect.json: e: normal "assets/short.png" is a damaged PNG
        \\
    );
}

test "effects: check asks for what the particles of an effect play" {
    try expectSaid(&.{.{ .path = "effects/rocks.effect.json", .text =
        \\{"length": 1, "emitters": [{"name": "a", "rate": 1, "collide": "ground", "plays": {"effect": "explosion"}},
        \\ {"name": "b", "rate": 1, "plays": {"effect": "explosio", "on": "death"}}, {"name": "c", "rate": 1, "plays": {"effect": "xyzzyplugh", "on": "birth"}},
        \\ {"name": "d", "rate": 1, "collide": "physics", "plays": {"effect": "rocks"}}]}
    }}, "", "",
        \\err effects/rocks.effect.json: b: plays "explosio", and there is no such effect; did you mean "explosion"?
        \\err effects/rocks.effect.json: c: plays "xyzzyplugh", and there is no effects/xyzzyplugh.effect.json and no ready effect of that name
        \\warn effects/rocks.effect.json: d: plays the effect it is in: that goes on 3 times and ends
        \\
    );
}

test "effects: check warns of what waits for a hit that never comes" {
    try expectSaid(&.{.{ .path = "effects/stones.effect.json", .text =
        \\{"length": 1, "emitters": [{"name": "stones", "burst": 3, "plays": {"effect": "dust"}}, {"name": "chips", "parent": {"emitter": "stones", "on": "hit"}},
        \\ {"name": "drops", "burst": 3, "collide": "ground", "plays": {"effect": "splash"}}, {"name": "rings", "parent": {"emitter": "drops", "on": "hit"}}]}
    }}, "", "",
        \\warn effects/stones.effect.json: stones: plays "dust" where its particles land, and they fly through everything: give it a collide, or play it on death
        \\warn effects/stones.effect.json: chips: starts where the particles of stones land, and those fly through everything: give stones a collide
        \\
    );
}

test "effects: check takes a baked sheet for the picture of a particle, and of nothing else" {
    const side = 16;
    var rgba: [side * side * 2 * 4]u8 = @splat(120);
    const sheet: effects.bake.Sheet = .{ .width = side, .height = side * 2, .rgba = &rgba, .burning = &.{}, .hot = false, .filled = 1 };
    const file = try effects.six_file.encode(allocator, "assets/effects/puff.six.jpg", &sheet);
    defer allocator.free(file);
    try expectSaid(&.{
        .{ .path = "assets/effects/puff.six.jpg", .text = file },
        .{ .path = "assets/effects/torn.six.jpg", .text = "puff" },
        .{ .path = "effects/puff.effect.json", .text =
        \\{"length": 1, "emitters": [{"name": "a", "rate": 1, "sprite": "assets/effects/puff.six.jpg"}, {"name": "c", "rate": 1, "sprite": "assets/effects/torn.six.jpg"}],
        \\ "decals": [{"name": "b", "sprite": "assets/effects/puff.six.jpg"}]}
        },
    }, "", "",
        \\err effects/puff.effect.json: c: sprite "assets/effects/torn.six.jpg" is not a PNG or JPEG file
        \\err effects/puff.effect.json: b: sprite "assets/effects/puff.six.jpg" is not a PNG
        \\
    );
}

test "effects: check warns of smoke in a box that nothing stands in for" {
    const flowing =
        \\{"length": 1, "emitters": [{"name": "far_smoke", "rate": 1, "sprite": "smoke"}],
        \\ "fluids": [{"name": "smoke", "pours": [{"smoke": 8}]INSTEAD}]}
    ;
    const alone = try std.mem.replaceOwned(u8, allocator, flowing, "INSTEAD", "");
    defer allocator.free(alone);
    const both = try std.mem.replaceOwned(u8, allocator, flowing, "INSTEAD", ", \"instead\": \"far_smoke\"");
    defer allocator.free(both);
    try expectSaid(&.{.{ .path = "effects/alone.effect.json", .text = alone }}, "", "",
        \\warn effects/alone.effect.json: smoke: nothing is drawn where the box is not (far away, in a browser, when four boxes are live already): name an emitter in instead
        \\
    );
    try expectSaid(&.{.{ .path = "effects/both.effect.json", .text = both }}, "", "", "");
}

test "effects: check warns of an effect there can never be room for" {
    const heavy =
        \\{"length": 1, "emitters": [{"name": "sand", "burst": 150000, "life": 1}, {"name": "dust", "burst": BURST, "life": 1}]}
    ;
    const over = try std.mem.replaceOwned(u8, allocator, heavy, "BURST", "150000");
    defer allocator.free(over);
    const under = try std.mem.replaceOwned(u8, allocator, heavy, "BURST", "90000");
    defer allocator.free(under);
    try expectSaid(&.{.{ .path = "effects/over.effect.json", .text = over }}, "", "",
        \\warn effects/over.effect.json: it wants room for 300032 particles at once, and all effects of a picture together have 262144: it is not drawn. Lower a rate, a burst or a life, or give `most`
        \\
    );
    try expectSaid(&.{.{ .path = "effects/under.effect.json", .text = under }}, "", "", "");
}

test "effects: check reads what a play_effect row names" {
    try expectSaid(&.{good}, "{\"effect\":\"torch\"}",
        \\{"on": "enter", "do": "play_effect", "target": "torch", "value": "size=2 speed=0.5 seed=7 density=3"}, {"on": "exit", "do": "play_effect"}
    , "");
    // One of the ready set has its settings too.
    try expectSaid(&.{}, "",
        \\{"on": "enter", "do": "play_effect", "target": "explosion", "value": "strength=2"}
    , "");
    try expectSaid(&.{good}, "",
        \\{"on": "enter", "do": "play_effect", "target": "lantern", "value": "big"}
    ,
        \\err scenes/main.json: "Torch" (id 1): Trigger reaction 1 plays the effect "lantern", and there is no effects/lantern.effect.json and no ready effect of that name
        \\err scenes/main.json: "Torch" (id 1): Trigger reaction 1 plays an effect with "big", which is not settings: write name=value with spaces between, as in size=2 color=#ff8800
        \\
    );
}

test "effects: check warns of a row that gives its effect what the file does not have" {
    try expectSaid(&.{good}, "",
        \\{"on": "enter", "do": "play_effect", "target": "torch", "value": "densty=3 size=2"}, {"on": "exit", "do": "play_effect", "target": "torch", "value": "wetness=3 density=#ff0000"}
    ,
        \\warn scenes/main.json: "Torch" (id 1): Trigger reaction 1 gives "densty", and the effect torch has no such setting; did you mean "density"?
        \\warn scenes/main.json: "Torch" (id 1): Trigger reaction 2 gives "wetness", and the effect torch has no such setting
        \\warn scenes/main.json: "Torch" (id 1): Trigger reaction 2 gives "density" to the effect torch as the other kind: it is a number
        \\
    );
    // A file that does not read has said so for itself, and only that.
    try expectSaid(&.{.{ .path = "effects/torch.effect.json", .text = "{\"length\": -1}" }}, "",
        \\{"on": "enter", "do": "play_effect", "target": "torch", "value": "densty=3"}
    , "err effects/torch.effect.json: length: -1 is out of range: it goes from 0.01 to 600\n");
}

test "effects: check warns of a row that plays its entity's own effect where there is none, or gives it settings" {
    try expectSaid(&.{good}, "",
        \\{"on": "enter", "do": "play_effect"}
    ,
        \\warn scenes/main.json: "Torch" (id 1): Trigger reaction 1 plays the entity's own effect, and it has none: name one, or give the entity an Effect
        \\
    );
    try expectSaid(&.{good}, "{\"effect\":\"torch\"}",
        \\{"on": "enter", "do": "play_effect", "value": "size=2"}
    ,
        \\warn scenes/main.json: "Torch" (id 1): Trigger reaction 1 plays the entity's own effect, which has its settings in its Effect: "size=2" is not read
        \\
    );
}
