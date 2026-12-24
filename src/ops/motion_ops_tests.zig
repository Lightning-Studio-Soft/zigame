//! Screens that move, with the whole Session (`motion_ops.zig`).
const std = @import("std");
const components = @import("../components/mod.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const kit_mod = @import("screen_test_kit.zig");
const motion_ops = @import("motion_ops.zig");
const ops_mod = @import("ops.zig");
const ui = @import("../ui/mod.zig");

const Kit = kit_mod.Kit;
const Session = ops_mod.Session;
const Node = ui.layout.Node;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectApprox = std.testing.expectApproxEqAbs;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const scene = kit_mod.gameScene(
    "\"Script\":{\"path\":\"scripts/told.lua\"}," ++
        "\"Variables\":{\"vars\":[{\"name\":\"used\"},{\"name\":\"gone\"},{\"name\":\"came\"}]}",
);
const told_lua =
    \\local function count(name) zigame.vars.set(name, zigame.vars.get(name) + 1) end
    \\zigame.on("screen_hidden", function(event) if event.screen == "bag" then count("gone") end end)
    \\zigame.on("screen_shown", function(event) if event.screen == "bag" then count("came") end end)
;

/// A button in the middle of the window, under where the bag comes.
const hud =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Hud","components":{"Screen":{"pauses_world":false,"captures_input":false,"interactive":"pointer","layer":"hud"}}},
    \\{"id":1,"name":"Use","parent":0,"components":{"Button":{"label":"Use","size":[200,100],"reactions":[{"on":"click","do":"add_to_variable","target":"used","value":"1"}]}}}]}
;
/// It fades in and out for half a second, and its title and its hint do what they are told.
const bag =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Bag","components":{"Screen":{"pauses_world":false,"captures_input":false,"interactive":"pointer","layer":"window"}}},
    \\{"id":1,"name":"Card","parent":0,"components":{"Panel":{"size":[600,400],"padding":0,"width_mode":"pixels","height_mode":"pixels"},
    \\ "Motion":{"moves":[{"seconds":0.5,"ease":"linear"},{"kind":"slide","by":[0,60],"seconds":0.5,"ease":"linear"},{"on":"hide","seconds":0.5,"ease":"linear"}]}}},
    \\{"id":2,"name":"Take","parent":1,"components":{"Button":{"label":"Take","size":[200,100]}}},
    \\{"id":3,"name":"Title","parent":0,"components":{"Text":{"text":"The bag","anchor":"top"},"Motion":{"moves":[{"on":"call","kind":"pulse","amount":2,"seconds":0.5,"ease":"linear"}]}}}]}
;
/// It comes and goes at once, and its one thing slides in.
const door =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Door","components":{"Screen":{"pauses_world":false,"captures_input":false}}},
    \\{"id":1,"name":"Leaf","parent":0,"components":{"Text":{"text":"A door","anchor":"bottom"},"Motion":{"moves":[{"kind":"slide","seconds":1}]}}}]}
;
/// Nothing on it moves.
const plain =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Plain","components":{"Screen":{"pauses_world":false,"captures_input":false}}},
    \\{"id":1,"name":"Words","parent":0,"components":{"Text":{"text":"Words"}}}]}
;
const options =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Options","components":{"Screen":{}}},
    \\{"id":1,"name":"Still","parent":0,"components":{"Toggle":{"label":"Keep still","bind":"setting.still","anchor":"top"}}},
    \\{"id":2,"name":"Said","parent":0,"components":{"Text":{"text":"{setting.still}"}}}]}
;
/// One line that is there while something was used, and fades both ways.
const note =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Note","components":{"Screen":{"pauses_world":false,"captures_input":false}}},
    \\{"id":1,"name":"Found","parent":0,"components":{"Text":{"text":"You used one"},"ShowWhen":{"when":"{used} > 0"},
    \\ "Motion":{"moves":[{"seconds":0.5},{"on":"hide","seconds":0.5}]}}}]}
;
const files = [_]kit_mod.File{
    .{ .path = "scenes/main.json", .text = scene },
    .{ .path = "scripts/told.lua", .text = told_lua },
    .{ .path = "ui/hud.json", .text = hud },
    .{ .path = "ui/bag.json", .text = bag },
    .{ .path = "ui/door.json", .text = door },
    .{ .path = "ui/plain.json", .text = plain },
    .{ .path = "ui/options.json", .text = options },
    .{ .path = "ui/note.json", .text = note },
};

fn count(kit: *Kit, name: []const u8) f64 {
    return components.variables_mod.tableConst(&kit.session.world).?.get(name).?.number;
}

/// How the widget `name` is painted in this frame; null when it is not.
fn painted(kit: *Kit, name: []const u8) !?ui.layout.Drawn {
    return paintedIn(kit, .{ 1920, 1080 }, name);
}

fn paintedIn(kit: *Kit, window: [2]u32, name: []const u8) !?ui.layout.Drawn {
    var nodes: std.ArrayList(Node) = .empty;
    defer nodes.deinit(allocator);
    try kit.session.presentationNodes(window[0], window[1], &nodes);
    for (nodes.items) |*node| if (node.part == .none and std.mem.eql(u8, node.name, name)) return node.drawn;
    return null;
}

fn seen(kit: *Kit, name: []const u8) !f32 {
    return (try painted(kit, name) orelse return error.NoSuchNode).seen;
}

fn open(names: []const []const u8) !Kit {
    var kit = try Kit.init(&files);
    errdefer kit.deinit();
    // The script listens from the first frame on.
    try kit.step(1);
    for (names) |name| try kit.show(name);
    return kit;
}

/// A frame and a half of a fade that takes 30: whether a host paints before the first step or
/// after it is its own affair.
const a_frame: f32 = 1.6 / 30.0;

test "ops.motion: a window fades in, and is painted until it has faded out and is gone for everybody else at once" {
    var kit = try open(&.{ "hud", "bag" });
    defer kit.deinit();
    try kit.step(1);
    try expectApprox(@as(f32, 0), try seen(&kit, "Card"), a_frame);
    try expectApprox(@as(f32, 60), (try painted(&kit, "Take")).?.by[1], 3);
    try kit.step(15);
    try expectApprox(@as(f32, 0.5), try seen(&kit, "Card"), a_frame);
    try expectApprox(@as(f32, 0.5), try seen(&kit, "Take"), a_frame);
    try kit.step(20);
    try expect((try painted(&kit, "Card")).?.isRest() and (try painted(&kit, "Take")).?.isRest());
    try expectEqual(@as(f64, 1), count(&kit, "came"));

    try kit.session.ops().hideScreen(.{ .name = "bag" });
    try expect(!kit.shown("bag"));
    try expectEqual(@as(f32, 1), try seen(&kit, "Card"));
    try kit.step(2);
    try expectEqual(@as(f64, 1), count(&kit, "gone"));
    // What was under it is pressed, where its own button is still seen.
    try kit.tap(.{ .kind = .mouse_button, .name = "left", .x = 960, .y = 540 }, 2);
    try expectEqual(@as(f64, 1), count(&kit, "used"));
    try kit.step(9);
    try expectApprox(@as(f32, 0.5), try seen(&kit, "Take"), a_frame);
    try expectEqual(@as(f32, 1), try seen(&kit, "Use"));
    try kit.step(20);
    try expectEqual(@as(?ui.layout.Drawn, null), try painted(&kit, "Card"));
    try expectEqual(@as(usize, 0), kit.session.screens.leaving.items.len);
    try expectEqual(@as(f64, 1), count(&kit, "gone"));
}

test "ops.motion: a match that goes back finds a window on its way out or gone, and one shown on a wrong guess goes its own way" {
    var kit = try open(&.{"bag"});
    defer kit.deinit();
    const session = kit.session;
    const screens = &session.screens;
    try kit.step(40);
    const first = screens.find("bag").?;
    const save = try screens.save();

    // On its way out: it comes back from there.
    try expect(session.hideScreenNamed("bag"));
    try kit.step(16);
    try expectEqual(@as(usize, 1), screens.leaving.items.len);
    try screens.goBack(&save);
    try expectEqual(@as(usize, 0), screens.leaving.items.len);
    try expectEqual(first, screens.find("bag").?);
    const half = try seen(&kit, "Card");
    try expect(half > 0.2 and half < 0.8);
    try kit.step(40);
    try expect((try painted(&kit, "Card")).?.isRest());

    // Gone: it comes as it did the first time.
    try expect(session.hideScreenNamed("bag"));
    try kit.step(40);
    try expectEqual(@as(usize, 0), screens.leaving.items.len);
    try expectEqual(@as(usize, 1), screens.aside.items.len);
    try screens.goBack(&save);
    try expectEqual(first, screens.find("bag").?);
    try kit.step(1);
    try expect(try seen(&kit, "Card") < 0.2);
    try kit.step(40);
    try expect((try painted(&kit, "Card")).?.isRest());

    // Another one of that name came before it had gone. That was a wrong guess: it goes, and is seen to.
    try expect(session.hideScreenNamed("bag"));
    try kit.step(10);
    try session.showScreenNamed("bag", false);
    try kit.step(10);
    try expect(screens.find("bag").? != first);
    try screens.goBack(&save);
    try expectEqual(first, screens.find("bag").?);
    // The other one went on from a copy of its movement: this one is where it was.
    const kept = try seen(&kit, "Card");
    try expect(kept > 0.5 and kept < 0.85);
    try kit.step(1);
    try expectEqual(@as(usize, 1), screens.leaving.items.len);
    try expectEqual(@as(usize, 0), screens.aside.items.len);
    try kit.step(40);
    try expectEqual(@as(usize, 0), screens.leaving.items.len);

    // No save has it any more: gone is gone.
    screens.forget(&save);
    try expect(session.hideScreenNamed("bag"));
    try kit.step(40);
    try expectEqual(@as(usize, 0), screens.leaving.items.len + screens.aside.items.len);
}

test "ops.motion: in a narrow window that shows everything smaller a thing slides as much less" {
    var kit = try Kit.initSized(&files, 390, 844);
    defer kit.deinit();
    try kit.session.ops().setTheme(.{ .json = "{\"min_width\":1200}" });
    try kit.step(1);
    try kit.show("bag");
    try kit.step(1);
    // 60 of the file's pixels to go, of which 1200 are 390 here.
    try expectApprox(@as(f32, 60.0 * 390.0 / 1200.0), (try paintedIn(&kit, .{ 390, 844 }, "Take")).?.by[1], 1.5);
}

test "ops.motion: a window that is shown again on its way out comes back from there, and there is one of it" {
    var kit = try open(&.{"bag"});
    defer kit.deinit();
    try kit.step(40);
    try kit.session.ops().hideScreen(.{ .name = "bag" });
    try kit.step(21);
    try expectApprox(@as(f32, 0.3), try seen(&kit, "Card"), a_frame);
    try kit.show("bag");
    try kit.step(1);
    try expectApprox(@as(f32, 0.35), try seen(&kit, "Card"), a_frame);
    try kit.step(6);
    try expectApprox(@as(f32, 0.55), try seen(&kit, "Card"), a_frame);
    try expectEqual(@as(usize, 0), kit.session.screens.leaving.items.len);
    try kit.step(20);
    try expect((try painted(&kit, "Card")).?.isRest());

    // Once it had gone it comes as it did the first time.
    try kit.session.ops().hideScreen(.{ .name = "bag" });
    try kit.step(40);
    try kit.show("bag");
    try kit.step(1);
    try expectApprox(@as(f32, 0), try seen(&kit, "Card"), a_frame);
}

test "ops.motion: a script begins what waits for it, and is told when nothing does" {
    var kit = try open(&.{"bag"});
    defer kit.deinit();
    try kit.step(40);
    try expect((try painted(&kit, "Title")).?.isRest());
    var result = try kit.session.ops().runLua(allocator, .{ .source = "return { zigame.ui.play('bag', 'Title'), zigame.ui.play('Title'), zigame.ui.play('Card'), zigame.ui.play('Take'), zigame.ui.play('Nobody') }" });
    defer result.deinit();
    try expectEqualStrings("[true,true,false,false,false]", result.value_json);
    try kit.step(15);
    try expectApprox(@as(f32, 2), (try painted(&kit, "Title")).?.zoom, 0.05);
    try expect((try painted(&kit, "Card")).?.isRest());
    try kit.step(20);
    try expect((try painted(&kit, "Title")).?.isRest());
}

test "ops.motion: a player who wants things still gets fades alone, and their wish is kept" {
    var kit = try open(&.{"options"});
    defer kit.deinit();
    try kit.step(2);
    try expect(gameflow_ops.progressOf(kit.session).still == null);
    try expectEqualStrings("Off", kit.session.screens.find("options").?.world.getComponent(2, components.Text).?.getText());
    try kit.tap(.{ .kind = .gamepad_button, .name = "south" }, 2);
    try expectEqual(@as(?bool, true), gameflow_ops.progressOf(kit.session).still);
    try expectEqualStrings("On", kit.session.screens.find("options").?.world.getComponent(2, components.Text).?.getText());
    try kit.session.ops().hideScreen(.{ .name = "options" });
    try kit.show("bag");
    try kit.step(16);
    const card = (try painted(&kit, "Card")).?;
    try expectApprox(@as(f32, 0.5), card.seen, a_frame);
    try expectEqual([2]f32{ 0, 0 }, card.by);

    // The next day too, and before they say anything it is as their machine says.
    kit.session.deinit();
    kit.session = try Session.open(allocator, std.testing.io, kit.root);
    try expectEqual(@as(?bool, true), gameflow_ops.progressOf(kit.session).still);
    try expect(motion_ops.isStill(kit.session));
    gameflow_ops.progressOf(kit.session).still = null;
    try expect(!motion_ops.isStill(kit.session));
    kit.session.screen_state.motion.host_is_still = true;
    try expect(motion_ops.isStill(kit.session));
}

test "ops.motion: a rollback moves nothing on, and a picture taken before the first frame has it at rest" {
    var kit = try open(&.{"bag"});
    defer kit.deinit();
    kit.session.screen_state.motion.is_picture = true;
    try expect((try painted(&kit, "Card")).?.isRest());
    kit.session.screen_state.motion.is_picture = false;
    try expectEqual(@as(f32, 0), try seen(&kit, "Card"));
    try kit.step(10);
    const before = (try painted(&kit, "Card")).?;
    // A picture of what is on its way is of that.
    kit.session.screen_state.motion.is_picture = true;
    try expectEqual(before, (try painted(&kit, "Card")).?);
    kit.session.screen_state.motion.is_picture = false;
    kit.session.resimulating = true;
    try kit.step(5);
    kit.session.resimulating = false;
    try expectEqual(before, (try painted(&kit, "Card")).?);
    // A script that runs again gets the answer it had, and nothing begins a second time.
    kit.session.resimulating = true;
    try expect(motion_ops.fromScript(kit.session, "bag", "Title"));
    try expect(!motion_ops.fromScript(kit.session, "bag", "Take"));
    kit.session.resimulating = false;
    try kit.step(5);
    try expect((try painted(&kit, "Title")).?.isRest());
    try kit.session.ops().hideScreen(.{ .name = "bag" });
    kit.session.resimulating = true;
    try kit.step(60);
    kit.session.resimulating = false;
    try expect((try painted(&kit, "Card")) != null);
}

test "ops.motion: what goes is painted where it stood, over what it was over and under what was over it" {
    var kit = try open(&.{ "hud", "bag", "door" });
    defer kit.deinit();
    try kit.step(70);
    try kit.session.ops().hideScreen(.{ .name = "bag" });
    try kit.step(5);
    var nodes: std.ArrayList(Node) = .empty;
    defer nodes.deinit(allocator);
    try kit.session.presentationNodes(1920, 1080, &nodes);
    var order: [3][]const u8 = undefined;
    var many: usize = 0;
    for (nodes.items) |*node| for ([_][]const u8{ "Use", "Card", "Leaf" }) |name| {
        if (node.part != .none or !std.mem.eql(u8, node.name, name)) continue;
        order[many] = name;
        many += 1;
    };
    try expectEqual(@as(usize, 3), many);
    try expectEqualStrings("Use", order[0]);
    try expectEqualStrings("Card", order[1]);
    try expectEqualStrings("Leaf", order[2]);
}

test "ops.motion: of many that go at once the first are gone, and no more than eight are painted" {
    var kit = try open(&.{});
    defer kit.deinit();
    var buffer: [24]u8 = undefined;
    for (0..12) |index| {
        try kit.save(try std.fmt.bufPrint(&buffer, "ui/bag{d}.json", .{index}), bag);
        try kit.show(try std.fmt.bufPrint(&buffer, "bag{d}", .{index}));
    }
    try kit.step(40);
    for (0..12) |index| try kit.session.ops().hideScreen(.{ .name = try std.fmt.bufPrint(&buffer, "bag{d}", .{index}) });
    const leaving = kit.session.screens.leaving.items;
    try expectEqual(@as(usize, 8), leaving.len);
    try expectEqualStrings("bag4", leaving[0].name());
    try expectEqualStrings("bag11", leaving[7].name());
    try kit.step(40);
    try expectEqual(@as(usize, 0), kit.session.screens.leaving.items.len);
}

test "ops.motion: what does not move is laid out once and knows of nothing, and neither is what moves laid out for that" {
    var kit = try open(&.{ "plain", "bag" });
    defer kit.deinit();
    try kit.step(3);
    const still = kit.session.screens.find("plain").?;
    const moving = kit.session.screens.find("bag").?;
    const laid = [2]u64{ still.view.stats.passes, moving.view.stats.passes };
    try kit.step(10);
    try expectEqual(laid, [2]u64{ still.view.stats.passes, moving.view.stats.passes });
    try expect(moving.view.motions.is_moving);
    try expect(still.view.motions.isEmpty() and still.view.motions.clock == 0 and !still.view.motions.is_moving);
    try kit.session.ops().hideScreen(.{ .name = "plain" });
    try expectEqual(@as(?ui.layout.Drawn, null), try painted(&kit, "Words"));
}

test "ops.motion: a game that is stopped leaves nothing half way: what went is gone, and what was up is there" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    const ops = kit.session.ops();
    // Somebody has the door up to work on, and plays.
    try ops.setPlayState(.stopped);
    try kit.show("door");
    try ops.setPlayState(.playing);
    try kit.show("bag");
    try kit.step(40);
    try ops.hideScreen(.{ .name = "bag" });
    try ops.hideScreen(.{ .name = "door" });
    try kit.show("door");
    try kit.step(1);
    try expect((try painted(&kit, "Card")) != null);
    try expect(!(try painted(&kit, "Leaf")).?.isRest());
    try ops.setPlayState(.stopped);
    try expectEqual(@as(?ui.layout.Drawn, null), try painted(&kit, "Card"));
    try expectEqual(@as(usize, 0), kit.session.screens.leaving.items.len);
    try expect((try painted(&kit, "Leaf")).?.isRest());
}

test "ops.motion: in a stopped game nothing takes time: what is put up is there, and what is taken down is gone" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    const ops = kit.session.ops();
    try ops.setPlayState(.stopped);
    try kit.show("bag");
    try expect((try painted(&kit, "Card")).?.isRest());
    try ops.hideScreen(.{ .name = "bag" });
    try expectEqual(@as(?ui.layout.Drawn, null), try painted(&kit, "Card"));
    // The same for a widget of a screen that stays, which waits for something.
    try kit.show("note");
    try expectEqual(@as(?ui.layout.Drawn, null), try painted(&kit, "Found"));
    _ = components.variables_mod.setNumber(&kit.session.world, "used", 1);
    try expect((try painted(&kit, "Found")).?.isRest());
    _ = components.variables_mod.setNumber(&kit.session.world, "used", 0);
    try expectEqual(@as(?ui.layout.Drawn, null), try painted(&kit, "Found"));

    // What is up when the game begins comes with it.
    try kit.show("bag");
    try expect((try painted(&kit, "Card")).?.isRest());
    try ops.setPlayState(.playing);
    try kit.step(1);
    try expectApprox(@as(f32, 0), try seen(&kit, "Card"), a_frame);
    try kit.step(15);
    try expectApprox(@as(f32, 0.5), try seen(&kit, "Card"), a_frame);
    // It was up at Play, so it is after Stop, and it goes without a way to go.
    try ops.setPlayState(.stopped);
    try expect((try painted(&kit, "Card")).?.isRest());
    try ops.hideScreen(.{ .name = "bag" });
    try expectEqual(@as(?ui.layout.Drawn, null), try painted(&kit, "Card"));
    try expectEqual(@as(usize, 0), kit.session.screens.leaving.items.len);
}

test "ops.motion: a screen put up while the game is paused is seen, and one that had no frame leaves nothing behind" {
    var kit = try open(&.{});
    defer kit.deinit();
    const ops = kit.session.ops();
    try ops.setPlayState(.paused);
    try kit.show("bag");
    try expect((try painted(&kit, "Card")).?.isRest());
    try ops.hideScreen(.{ .name = "bag" });
    try expectEqual(@as(?ui.layout.Drawn, null), try painted(&kit, "Card"));
    try expectEqual(@as(usize, 0), kit.session.screens.leaving.items.len);
    // Frame by frame it comes as it does in the game.
    try kit.show("bag");
    _ = try painted(&kit, "Card");
    try kit.step(1);
    try expectApprox(@as(f32, 0), try seen(&kit, "Card"), a_frame);
    try kit.step(15);
    try expectApprox(@as(f32, 0.5), try seen(&kit, "Card"), a_frame);
    // While the game plays the first frame of a fade is painted as that.
    try ops.hideScreen(.{ .name = "bag" });
    try kit.step(40);
    try ops.setPlayState(.playing);
    try kit.show("bag");
    try expectEqual(@as(f32, 0), try seen(&kit, "Card"));
}

/// A thing that turns round by itself, on a screen that stops the game.
const turntable =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Turntable","components":{"Screen":{"pauses_world":true}}},
    \\{"id":1,"name":"Prize","parent":0,"components":{"ModelView":{"model":"cube","yaw":0,"spin":60}}}]}
;

/// Of the model in the widget `name`: how long it has been there, how far it has turned by
/// itself, and how far somebody turned it.
const Turned = struct { seconds: f64, by_itself: f32, by_hand: f64 };

fn turnedOf(kit: *Kit, name: []const u8) !Turned {
    var nodes: std.ArrayList(Node) = .empty;
    defer nodes.deinit(allocator);
    try kit.session.presentationNodes(1920, 1080, &nodes);
    for (nodes.items) |*node| {
        if (std.mem.eql(u8, node.name, name)) return .{ .seconds = node.seconds, .by_itself = node.turned, .by_hand = node.value };
    }
    return error.NoSuchNode;
}

test "ops.motion: a 3D model turns by itself while the game waits, and stands for a player who wants things still" {
    var kit = try Kit.init(&files ++ [_]kit_mod.File{.{ .path = "ui/turntable.json", .text = turntable }});
    defer kit.deinit();
    try kit.show("turntable");
    try kit.step(1);
    const begun = try turnedOf(&kit, "Prize");
    try kit.step(30);
    const half = try turnedOf(&kit, "Prize");
    try expectApprox(@as(f64, 0.5), half.seconds - begun.seconds, 1e-6);
    try expectApprox(@as(f32, 30), half.by_itself - begun.by_itself, 0.01);
    // It is only painted turned: nobody has turned it.
    try expectEqual(@as(f64, 0), half.by_hand);

    // Its clip goes on for them.
    gameflow_ops.progressOf(kit.session).still = true;
    try kit.step(30);
    const still = try turnedOf(&kit, "Prize");
    try expectEqual(half.by_itself, still.by_itself);
    try expectApprox(@as(f64, 1), still.seconds - begun.seconds, 1e-6);

    // Ticks that a rollback runs again are no new frames of it.
    kit.session.resimulating = true;
    try kit.step(5);
    kit.session.resimulating = false;
    try expectEqual(still, try turnedOf(&kit, "Prize"));
}

/// A thing whose card fades in.
const shelf =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Shelf","components":{"Screen":{"pauses_world":false,"captures_input":false,"interactive":"pointer","layer":"window"}}},
    \\{"id":1,"name":"Jar","parent":0,"components":{"Button":{"label":"A jar","size":[200,100]},"Tooltip":{"template":"Note","delay":0}}},
    \\{"id":2,"name":"Note","parent":0,"components":{"Panel":{"visible":false,"size":[300,100],"width_mode":"pixels","height_mode":"pixels"},
    \\ "Motion":{"moves":[{"seconds":0.5,"ease":"linear"}]}}},
    \\{"id":3,"name":"Says","parent":2,"components":{"Text":{"text":"Full of honey"}}}]}
;

test "ops.motion: a tooltip's card fades in each time it comes, and then stands" {
    var kit = try Kit.init(&files ++ [_]kit_mod.File{.{ .path = "ui/shelf.json", .text = shelf }});
    defer kit.deinit();
    try kit.show("shelf");
    try kit.step(2);
    for (0..2) |_| {
        try expectEqual(@as(?ui.layout.Drawn, null), try painted(&kit, "Note"));
        try kit.inject(.{ .kind = .mouse_move, .x = 960, .y = 540 });
        var waited: u32 = 0;
        while (try painted(&kit, "Note") == null) : (waited += 1) {
            if (waited == 10) return error.NoCard;
            try kit.step(1);
        }
        const came = try seen(&kit, "Note");
        try expect(came < 0.1);
        try kit.step(15);
        try expectApprox(came + 0.5, try seen(&kit, "Note"), a_frame);
        try kit.step(20);
        try expect((try painted(&kit, "Note")).?.isRest());
        try kit.inject(.{ .kind = .mouse_move, .x = 100, .y = 100 });
        try kit.step(3);
    }
}
