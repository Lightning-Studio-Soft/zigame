//! What `zigame check` says about the 3D models on a screen (`ui_validate_models.zig`), word
//! for word.
const std = @import("std");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const kit_mod = @import("../ops/screen_test_kit.zig");
const Session = @import("../ops/ops.zig").Session;

const Kit = kit_mod.Kit;
const allocator = std.testing.allocator;

/// A hero to see, a place where nobody is, and what the game knows.
const scene =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Camera","components":{"Transform":{"position":[0,2,6]},"Camera":{}}},
    \\{"id":1,"name":"Game","components":{"Screens":{"screens":[{"name":"page","path":"ui/page.json"}]},"Levels":{"levels":[{"name":"One","scene":"scenes/main.json"}]},"Variables":{"vars":[{"name":"chosen","kind":"text","text":"Hero"},{"name":"pose","kind":"text","text":"Idle"}]}}},
    \\{"id":2,"name":"Hero","components":{"Transform":{}}},
    \\{"id":3,"name":"Body","parent":2,"components":{"Transform":{},"MeshRenderer":{"mesh":"assets/walker.glb"}}},
    \\{"id":4,"name":"Spawn","components":{"Transform":{}}}]}
;

/// What `check` says about `ui/page.json` of these widgets, a line each, sorted.
fn said(screen: []const u8, widgets: []const u8) ![]u8 {
    const text = try std.fmt.allocPrint(allocator, "{{\"zigame_scene\":1,\"entities\":[{{\"id\":0,\"name\":\"Root\",\"components\":{{\"Screen\":{s}}}}},{s}]}}", .{ screen, widgets });
    defer allocator.free(text);
    const walker = try anim_fixtures.walkerGlb(allocator);
    defer allocator.free(walker);
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = scene },
        .{ .path = "scenes/cave.json", .text = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Troll\",\"components\":{\"Transform\":{}}}]}" },
        .{ .path = "scripts/summon.lua", .text = "function on_start()\n  zigame.spawn(\"Dragon\")\nend\n" },
        .{ .path = "ui/page.json", .text = text },
        .{ .path = "assets/walker.glb", .text = walker },
        .{ .path = "assets/broken.glb", .text = "not a model at all, whatever it is called" },
        .{ .path = "data/goods.json", .text = "{\"rows\":[{\"id\":1,\"model\":\"assets/walker.glb\"},{\"id\":2},{\"id\":3,\"model\":\"cube\"}]}" },
        .{ .path = "data/lost.json", .text = "{\"rows\":[{\"id\":1,\"model\":\"assets/walker.glb\"},{\"id\":2,\"model\":\"assets/axe.glb\"},{\"id\":3,\"model\":\"assets/bow.glb\"}]}" },
    });
    defer kit.deinit();
    const result = try kit.session.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    for (result.diagnostics) |diagnostic| {
        if (std.mem.eql(u8, diagnostic.path orelse "", "ui/page.json")) try out.print(allocator, "{s}{s}\n", .{ if (diagnostic.severity == .err) "error: " else "", diagnostic.message });
    }
    return sorted(out.items);
}

/// The lines of `text` in the order of their letters: which is found first is not what these
/// tests are about.
fn sorted(text: []const u8) ![]u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);
    var each = std.mem.tokenizeScalar(u8, text, '\n');
    while (each.next()) |line| try lines.append(allocator, line);
    std.mem.sortUnstable([]const u8, lines.items, {}, struct {
        fn isLess(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.isLess);
    return std.mem.join(allocator, "\n", lines.items);
}

fn expectSaid(screen: []const u8, widgets: []const u8, expected: []const u8) !void {
    const text = try said(screen, widgets);
    defer allocator.free(text);
    const wanted = try sorted(expected);
    defer allocator.free(wanted);
    try std.testing.expectEqualStrings(wanted, text);
}

test "project.ui_validate: 3D models that are there say nothing" {
    try expectSaid("{}",
        \\{"id":1,"name":"Doll","parent":0,"components":{"ModelView":{"entity":"Hero","turnable":true,"bind":"screen.turn"}}},
        \\{"id":2,"name":"Turn","parent":0,"components":{"Slider":{"bind":"screen.turn","min":-180,"max":180}}},
        \\{"id":3,"name":"Prize","parent":0,"components":{"ModelView":{"model":"assets/walker.glb","clip":"Walk","spin":30}}},
        \\{"id":4,"name":"Part","parent":0,"components":{"ModelView":{"model":"assets/walker.glb#Body"}}},
        \\{"id":5,"name":"Box","parent":0,"components":{"ModelView":{"model":"cube"}}},
        \\{"id":6,"name":"Goods","parent":0,"components":{"List":{"items":"data/goods.json"}}},
        \\{"id":7,"name":"Good","parent":6,"components":{"ModelView":{"model":"{item.model}"}}},
        \\{"id":8,"name":"Chosen","parent":0,"components":{"ModelView":{"entity":"{chosen}","clip":"{pose}"}}},
        \\{"id":9,"name":"Elsewhere","parent":0,"components":{"ModelView":{"entity":"Troll"}}},
        \\{"id":10,"name":"Summoned","parent":0,"components":{"ModelView":{"entity":"Dragon"}}}
    , "");
}

test "project.ui_validate: 3D models with nothing to show are told why" {
    try expectSaid("{}",
        \\{"id":1,"name":"Empty","parent":0,"components":{"ModelView":{}}},
        \\{"id":2,"name":"Both","parent":0,"components":{"ModelView":{"model":"cube","entity":"Hero"}}},
        \\{"id":3,"name":"Gone","parent":0,"components":{"ModelView":{"model":"assets/none.glb"}}},
        \\{"id":4,"name":"Icon","parent":0,"components":{"ModelView":{"model":"assets/icon.png"}}},
        \\{"id":5,"name":"Shape","parent":0,"components":{"ModelView":{"model":"hexagon"}}},
        \\{"id":6,"name":"Outside","parent":0,"components":{"ModelView":{"model":"../walker.glb"}}},
        \\{"id":7,"name":"Part","parent":0,"components":{"ModelView":{"model":"assets/walker.glb#Sword"}}},
        \\{"id":8,"name":"Dancer","parent":0,"components":{"ModelView":{"model":"assets/walker.glb","clip":"Dance"}}},
        \\{"id":9,"name":"Nobody","parent":0,"components":{"ModelView":{"entity":"Heroo"}}},
        \\{"id":10,"name":"Ghost","parent":0,"components":{"ModelView":{"entity":"Spawn"}}},
        \\{"id":11,"name":"Lost","parent":0,"components":{"List":{"items":"data/lost.json"}}},
        \\{"id":12,"name":"Row","parent":11,"components":{"ModelView":{"model":"{item.model}"}}}
    ,
        \\Empty shows nothing: "model" is a file, like assets/models/sword.glb, and "entity" is somebody of the game by their name
        \\Both names a model and an entity, and only the entity is shown: leave one of them out
        \\error: Gone shows "assets/none.glb", which is not in the project
        \\error: Icon shows "assets/icon.png", which is no model: that is a .glb or a .gltf file, or one of cube, sphere, plane, cylinder, cone and torus
        \\error: Shape shows "hexagon", which is no model: that is a .glb or a .gltf file, or one of cube, sphere, plane, cylinder, cone and torus
        \\error: Outside shows "assets/../walker.glb", which is not in the project
        \\error: Part shows "assets/walker.glb#Sword", and assets/walker.glb has no node called "Sword"
        \\Dancer plays "Dance", and assets/walker.glb has no clip called that (it has Idle, Walk, Run): it stands still
        \\Nobody shows the entity "Heroo", and no scene or script has one called that
        \\Ghost shows the entity "Spawn", which has no MeshRenderer, nor has anything under it, so there is nothing to see
        \\error: Row shows "{item.model}", and "assets/axe.glb" in row 2 of data/lost.json is not in the project, nor what 1 other row names
    );
}

test "project.ui_validate: a 3D model that is turned by nobody is told so, and so is one whose file is no model inside" {
    try expectSaid("{\"captures_input\":false,\"interactive\":\"none\"}",
        \\{"id":1,"name":"Doll","parent":0,"components":{"ModelView":{"entity":"Hero","turnable":true}}}
    , "Doll is turnable, and its screen takes no input (interactive is none and captures_input is off)");

    const text = try said("{}",
        \\{"id":1,"name":"Broken","parent":0,"components":{"ModelView":{"model":"assets/broken.glb"}}}
    );
    defer allocator.free(text);
    try std.testing.expectStringStartsWith(text, "error: Broken shows \"assets/broken.glb\", which cannot be read: ");
}
