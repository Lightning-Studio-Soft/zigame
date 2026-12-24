//! What `zigame check` says about a player's windows (`ui_validate_windows.zig`), word for
//! word.
const std = @import("std");
const kit_mod = @import("../ops/screen_test_kit.zig");
const Session = @import("../ops/ops.zig").Session;

const Kit = kit_mod.Kit;
const allocator = std.testing.allocator;

const scene = kit_mod.gameScene("\"Screens\":{\"screens\":[]},\"Levels\":{\"levels\":[{\"name\":\"One\",\"scene\":\"scenes/main.json\"}]}");

/// What `check` says about `ui/page.json` of these widgets, a line each, in order.
fn said(screen: []const u8, widgets: []const u8) ![]u8 {
    const text = try std.fmt.allocPrint(allocator, "{{\"zigame_scene\":1,\"entities\":[{{\"id\":0,\"name\":\"Root\",\"components\":{{\"Screen\":{s}}}}},{s}]}}", .{ screen, widgets });
    defer allocator.free(text);
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = scene },
        .{ .path = "ui/page.json", .text = text },
    });
    defer kit.deinit();
    const result = try kit.session.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (result.diagnostics) |diagnostic| {
        if (std.mem.eql(u8, diagnostic.path orelse "", "ui/page.json")) try out.print(allocator, "{s}\n", .{diagnostic.message});
    }
    return out.toOwnedSlice(allocator);
}

fn expectSaid(screen: []const u8, widgets: []const u8, expected: []const u8) !void {
    const text = try said(screen, widgets);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, text, "\n"));
}

const over_game = "{\"layer\":\"window\",\"pauses_world\":false,\"captures_input\":false,\"interactive\":\"focus\"}";
/// A box of 400 by 300.
const box = "\"Panel\":{\"size\":[400,300],\"width_mode\":\"pixels\",\"height_mode\":\"pixels\"}";

test "project.ui_validate: windows that can be moved, and are kept, say nothing" {
    try expectSaid(over_game,
        \\{"id":1,"name":"Bag","parent":0,"components":{
    ++ box ++
        \\,"Window":{"title":"Bag","resizes":true,"min_size":[200,200],"max_size":[800,0],"locks":true}}},
        \\{"id":2,"name":"Map","parent":0,"components":{
    ++ box ++
        \\,"Window":{"title":"Map","handle":"Heading"}}},{"id":3,"name":"Heading","parent":2,"components":{"Text":{"text":"The map"}}},
        \\{"id":4,"name":"Hud","parent":0,"components":{
    ++ box ++
        \\,"Window":{"title":"{screen.said}","handle":"Hud","keeps":false}}},
        \\{"id":5,"name":"Said","parent":0,"components":{"Slider":{"bind":"screen.said"}}}
    , "");
}

test "project.ui_validate: a window with nothing to take it by, or no box to move" {
    try expectSaid(over_game,
        \\{"id":1,"name":"Bare","parent":0,"components":{
    ++ box ++
        \\,"Window":{"locks":true}}},
        \\{"id":2,"name":"Words","parent":0,"components":{"Text":{"text":"No box"},"Window":{"title":"Words"}}},
        \\{"id":3,"name":"Map","parent":0,"components":{
    ++ box ++
        \\,"Window":{"handle":"Bare"}}},
        \\{"id":4,"name":"Whole","parent":0,"components":{"Panel":{},"Window":{"title":"All of it"}}}
    ,
        \\Bare moves and has nothing to take it by: a "title", or the name of a widget in it as its "handle"
        \\Bare has a lock and no "title", and the lock is a button in the title's bar
        \\Words has a Window and no Panel, and the Panel is the box it moves: put both on one entity
        \\Map is moved by "Bare", and nothing in it is called that
        \\Map has no "title", so nobody can move it with keys or a pad: its bar is where the focus takes it
        \\Whole is a Window as big as the whole screen, so there is nowhere to move it: give its Panel a "size" in pixels ("width_mode": "pixels", "height_mode": "pixels")
    );
}

test "project.ui_validate: a window something else puts in its place, and one nobody can move" {
    try expectSaid("{\"captures_input\":false}",
        \\{"id":1,"name":"Column","parent":0,"components":{"Panel":{"layout":"column"}}},
        \\{"id":2,"name":"Bag","parent":1,"components":{
    ++ box ++
        \\,"Window":{"title":"Bag"}}}
    ,
        \\Bag has a Window, and its screen takes no input, so nobody can move it: "interactive": "focus" with captures_input and pauses_world off is a window over the running game
        \\Bag has a Window and stands in Column, a column that keeps its room when it is moved away: put it straight under the screen
    );
}

test "project.ui_validate: a window whose place cannot be kept, and sizes that cannot be" {
    try expectSaid(over_game,
        \\{"id":1,"name":"Bag","parent":0,"components":{
    ++ box ++
        \\,"Window":{"title":"One","min_size":[500,100],"max_size":[400,50]}}},
        \\{"id":2,"name":"Bag","parent":0,"components":{
    ++ box ++
        \\,"Window":{"title":"Two","style":"chest"}}},
        \\{"id":3,"parent":0,"components":{
    ++ box ++
        \\,"Window":{"title":"@bag.title"}}}
    ,
        \\Bag is at least 500 and at most 400 pixels wide: min_size is the smaller one
        \\Bag is at least 100 and at most 50 pixels tall: min_size is the smaller one
        \\Bag has a max_size and "resizes" is off, so its Panel's own size is what it has
        \\Bag names style "chest", and the theme has neither that nor "chest_title", so it takes none (project.json theme.styles)
        \\a Window shows "@bag.title", and strings.json has no "bag.title"
        \\a Window has no name, and where the player put it is kept by its name: give its entity one, or turn "keeps" off
        \\two Windows are called Bag, so where the player put one of them is forgotten: give each a name of its own
    );
}
