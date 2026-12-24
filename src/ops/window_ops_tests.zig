//! A player's windows and their own file (docs/UI.md -> "Windows a player arranges"):
//! `window_ops.zig`.
const std = @import("std");
const capture_ops = @import("capture_ops.zig");
const components = @import("../components/mod.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const harness = @import("../harness/harness.zig");
const kit_mod = @import("screen_test_kit.zig");
const layout = @import("../ui/layout.zig");
const player_ops = @import("player_ops.zig");
const window_layout = @import("../ui/window_layout.zig");
const window_ops = @import("window_ops.zig");
const Session = @import("ops.zig").Session;

const Kit = kit_mod.Kit;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Rect = layout.Rect;

/// A game that says how hard its sticks are pushed, and counts its shots.
const scene = kit_mod.gameScene("\"Screens\":{\"screens\":[]},\"Script\":{\"path\":\"scripts/game.lua\"}," ++
    "\"Variables\":{\"vars\":[{\"name\":\"walked\"},{\"name\":\"looked\"},{\"name\":\"used\"},{\"name\":\"gone\"}]}");
const script =
    \\function on_update(self, dt)
    \\  if zigame.input.axis("leftx") ~= 0 then zigame.vars.set("walked", zigame.vars.get("walked") + 1) end
    \\  if zigame.input.axis("rightx") ~= 0 then zigame.vars.set("looked", zigame.vars.get("looked") + 1) end
    \\end
;

/// A window over the running game: 400 by 300 at `at`, with one button in it.
fn windowOf(comptime name: []const u8, comptime at: []const u8, comptime window: []const u8) []const u8 {
    return "{\"zigame_scene\":1,\"entities\":[" ++
        "{\"id\":0,\"name\":\"Root\",\"components\":{\"Screen\":{\"layer\":\"window\",\"pauses_world\":false,\"captures_input\":false,\"interactive\":\"focus\"," ++
        "\"reactions\":[{\"on\":\"custom\",\"event\":\"screen_hidden\",\"do\":\"add_to_variable\",\"target\":\"gone\",\"value\":\"1\"}]}}}," ++
        "{\"id\":1,\"name\":\"" ++ name ++ "\",\"parent\":0,\"components\":{\"Panel\":{\"anchor\":\"top_left\",\"pivot\":\"top_left\",\"offset\":[" ++ at ++ "],\"size\":[400,300],\"padding\":10,\"width_mode\":\"pixels\",\"height_mode\":\"pixels\",\"layout\":\"column\",\"justify\":\"start\"}," ++
        "\"Window\":{\"title\":\"" ++ name ++ "\"" ++ window ++ "}}}," ++
        "{\"id\":2,\"name\":\"Use\",\"parent\":1,\"components\":{\"Button\":{\"label\":\"Use\",\"size\":[200,60],\"reactions\":[{\"on\":\"click\",\"do\":\"add_to_variable\",\"target\":\"used\",\"value\":\"1\"}]}}}]}";
}

const files = [_]kit_mod.File{
    .{ .path = "scenes/main.json", .text = scene },
    .{ .path = "scripts/game.lua", .text = script },
    .{ .path = "ui/bag.json", .text = windowOf("Bag", "200,200", ",\"resizes\":true,\"locks\":true") },
    .{ .path = "ui/map.json", .text = windowOf("Map", "1000,300", "") },
    .{ .path = "ui/note.json", .text = windowOf("Note", "200,600", ",\"keeps\":false") },
    .{ .path = "ui/hud.json", .text = hud },
};

/// A button in the corner that keeps clear of the window's edges.
const hud = "{\"zigame_scene\":1,\"entities\":[" ++
    "{\"id\":0,\"name\":\"Root\",\"components\":{\"Screen\":{\"layer\":\"hud\",\"pauses_world\":false,\"captures_input\":false,\"interactive\":\"focus\"}}}," ++
    "{\"id\":1,\"name\":\"Heal\",\"parent\":0,\"components\":{\"Button\":{\"label\":\"Heal\",\"anchor\":\"bottom_left\",\"pivot\":\"bottom_left\",\"size\":[200,60],\"safe_area\":true," ++
    "\"reactions\":[{\"on\":\"click\",\"do\":\"add_to_variable\",\"target\":\"used\",\"value\":\"1\"}]}}}]}";

fn rectOf(kit: *Kit, name: []const u8) !Rect {
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(allocator);
    try kit.session.presentationNodes(1920, 1080, &nodes);
    for (nodes.items) |node| if (node.kind == .panel and std.mem.eql(u8, node.name, name)) return node.rect;
    return error.NoSuchWindow;
}

fn pieceOf(kit: *Kit, name: []const u8, part: layout.Part, piece: u32) !Rect {
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(allocator);
    try kit.session.presentationNodes(1920, 1080, &nodes);
    for (nodes.items) |node| if (node.part == part and node.piece == piece and std.mem.eql(u8, node.name, name)) return node.rect;
    return error.NoSuchPiece;
}

fn titleOf(kit: *Kit, name: []const u8) ![2]f32 {
    const bar = try pieceOf(kit, name, .title_bar, window_layout.title_piece);
    return .{ bar.x + 120, bar.y + bar.h / 2 };
}

fn press(kit: *Kit, at: [2]f32) !void {
    try kit.inject(.{ .kind = .mouse_move, .x = at[0], .y = at[1] });
    try kit.step(1);
    try kit.inject(.{ .kind = .mouse_button, .name = "left", .phase = .hold, .x = at[0], .y = at[1] });
    try kit.step(1);
}

fn move(kit: *Kit, at: [2]f32) !void {
    try kit.inject(.{ .kind = .mouse_move, .x = at[0], .y = at[1] });
    try kit.step(1);
}

fn letGo(kit: *Kit, at: [2]f32) !void {
    try kit.inject(.{ .kind = .mouse_button, .name = "left", .phase = .release, .x = at[0], .y = at[1] });
    try kit.step(2);
}

/// Drag a window by its title.
fn drag(kit: *Kit, name: []const u8, by: [2]f32) !void {
    const from = try titleOf(kit, name);
    try press(kit, from);
    try move(kit, .{ from[0] + by[0] / 2, from[1] + by[1] / 2 });
    try move(kit, .{ from[0] + by[0], from[1] + by[1] });
    try letGo(kit, .{ from[0] + by[0], from[1] + by[1] });
}

fn click(kit: *Kit, rect: Rect) !void {
    try kit.tap(.{ .kind = .mouse_button, .name = "left", .x = rect.x + rect.w / 2, .y = rect.y + rect.h / 2 }, 2);
}

fn pad(kit: *Kit, name: []const u8) !void {
    try kit.tap(.{ .kind = .gamepad_button, .name = name }, 2);
}

fn count(kit: *Kit, name: []const u8) f64 {
    return components.variables_mod.tableConst(&kit.session.world).?.get(name).?.number;
}

fn open(names: []const []const u8) !Kit {
    var kit = try Kit.init(&files);
    errdefer kit.deinit();
    for (names) |name| try kit.show(name);
    try kit.step(2);
    return kit;
}

/// The player quits, and starts the game again the next day.
fn comeBack(kit: *Kit) !void {
    kit.session.deinit();
    kit.session = try Session.open(allocator, std.testing.io, kit.root);
    try kit.session.loadDefaultScene();
    kit.session.ui_width = 1920;
    kit.session.ui_height = 1080;
    try kit.session.ops().setPlayState(.playing);
}

fn progressText(kit: *Kit) ![]u8 {
    const path = try gameflow_ops.progressPath(kit.session, allocator);
    defer allocator.free(path);
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(1 << 20));
}

test "ops.window: a window is where the player put it the next time, and the next day" {
    var kit = try open(&.{ "bag", "note" });
    defer kit.deinit();
    try drag(&kit, "Bag", .{ 300, 100 });
    try expectEqual(Rect{ .x = 500, .y = 300, .w = 400, .h = 300 }, try rectOf(&kit, "Bag"));
    try drag(&kit, "Note", .{ 100, 0 });
    try expectEqual(@as(f32, 300), (try rectOf(&kit, "Note")).x);
    const text = try progressText(&kit);
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "\"windows\"") != null);
    try expect(std.mem.indexOf(u8, text, "\"Note\"") == null);

    for ([_][]const u8{ "bag", "note" }) |name| {
        try kit.session.ops().hideScreen(.{ .name = name });
        try kit.step(2);
        try kit.show(name);
        try kit.step(2);
    }
    try expectEqual(@as(f32, 500), (try rectOf(&kit, "Bag")).x);
    // One that keeps nothing is where its file has it.
    try expectEqual(@as(f32, 200), (try rectOf(&kit, "Note")).x);

    try comeBack(&kit);
    try kit.show("bag");
    try kit.step(2);
    try expectEqual(Rect{ .x = 500, .y = 300, .w = 400, .h = 300 }, try rectOf(&kit, "Bag"));
}

test "ops.window: what was made bigger and what was locked is kept too, and none of it when it is all forgotten" {
    var kit = try open(&.{"bag"});
    defer kit.deinit();
    try press(&kit, .{ 598, 430 });
    try move(&kit, .{ 700, 430 });
    try letGo(&kit, .{ 700, 430 });
    try expectEqual(@as(f32, 502), (try rectOf(&kit, "Bag")).w);
    try click(&kit, try pieceOf(&kit, "Bag", .window_button, window_layout.lock_piece));
    try comeBack(&kit);
    try kit.show("bag");
    try kit.step(2);
    try expectEqual(@as(f32, 502), (try rectOf(&kit, "Bag")).w);
    try drag(&kit, "Bag", .{ 100, 100 });
    try expectEqual(@as(f32, 200), (try rectOf(&kit, "Bag")).x);

    try kit.session.ops().resetProgress();
    try kit.step(1);
    try expectEqual(@as(f32, 400), (try rectOf(&kit, "Bag")).w);
    try drag(&kit, "Bag", .{ 100, 100 });
    try expectEqual(@as(f32, 300), (try rectOf(&kit, "Bag")).x);
}

test "ops.window: what the game's next version lets nobody do is not kept from the last one" {
    var kit = try open(&.{"bag"});
    defer kit.deinit();
    try press(&kit, .{ 598, 430 });
    try move(&kit, .{ 700, 430 });
    try letGo(&kit, .{ 700, 430 });
    try drag(&kit, "Bag", .{ 100, 100 });
    try click(&kit, try pieceOf(&kit, "Bag", .window_button, window_layout.lock_piece));
    try kit.save("ui/bag.json", windowOf("Bag", "200,200", ""));
    try comeBack(&kit);
    try kit.show("bag");
    try kit.step(2);
    // It is where it was, as big as its file says, and nobody has to find a lock it no longer has.
    try expectEqual(Rect{ .x = 300, .y = 300, .w = 400, .h = 300 }, try rectOf(&kit, "Bag"));
    try drag(&kit, "Bag", .{ 50, 50 });
    try expectEqual(@as(f32, 350), (try rectOf(&kit, "Bag")).x);
}

test "ops.window: a file that is edited keeps the window where the player put it" {
    var kit = try open(&.{"bag"});
    defer kit.deinit();
    try drag(&kit, "Bag", .{ 300, 100 });
    // The same window under another number, with a line more in the file.
    const edited = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Root\",\"components\":{\"Screen\":{\"layer\":\"window\",\"pauses_world\":false,\"captures_input\":false,\"interactive\":\"focus\"}}}," ++
        "{\"id\":7,\"name\":\"Line\",\"parent\":0,\"components\":{\"Text\":{\"text\":\"New\"}}}," ++
        "{\"id\":9,\"name\":\"Bag\",\"parent\":0,\"components\":{\"Panel\":{\"anchor\":\"top_left\",\"pivot\":\"top_left\",\"offset\":[200,250],\"size\":[450,300],\"width_mode\":\"pixels\",\"height_mode\":\"pixels\"},\"Window\":{\"title\":\"The bag\"}}}]}";
    try kit.save("ui/bag.json", edited);
    try kit.step(2);
    try expectEqual(Rect{ .x = 500, .y = 350, .w = 450, .h = 300 }, try rectOf(&kit, "Bag"));
}

test "ops.window: its cross takes the screen down as hide_screen does" {
    var kit = try open(&.{ "bag", "map" });
    defer kit.deinit();
    try click(&kit, try pieceOf(&kit, "Bag", .window_button, window_layout.close_piece));
    try expect(!kit.shown("bag") and kit.shown("map"));
    try expectEqual(@as(f64, 1), count(&kit, "gone"));
}

test "ops.window: back puts a window that is in somebody's hand where it was, before it closes one" {
    var kit = try open(&.{"bag"});
    defer kit.deinit();
    const from = try titleOf(&kit, "Bag");
    try press(&kit, from);
    try move(&kit, .{ from[0] + 200, from[1] + 50 });
    try expectEqual(@as(f32, 400), (try rectOf(&kit, "Bag")).x);
    try kit.tap(.{ .kind = .key, .name = "Escape" }, 2);
    try expect(kit.shown("bag"));
    try expectEqual(@as(f32, 200), (try rectOf(&kit, "Bag")).x);
    // The hand has let go of it, though the button is still down.
    try move(&kit, .{ from[0] + 300, from[1] + 50 });
    try expectEqual(@as(f32, 200), (try rectOf(&kit, "Bag")).x);
    try letGo(&kit, .{ from[0] + 300, from[1] + 50 });
    try expect(gameflow_ops.progressOf(kit.session).windows.isEmpty());
    try kit.tap(.{ .kind = .key, .name = "Escape" }, 2);
    try expect(!kit.shown("bag"));
}

test "ops.window: with a pad over the running game the sticks are the window's while it is held, and the game's again after" {
    var kit = try open(&.{"bag"});
    defer kit.deinit();
    try pad(&kit, "dpup");
    try pad(&kit, "south");
    try expect(kit.session.screens.find("bag").?.view.windows.held != null);
    try pad(&kit, "dpright");
    try expectEqual(@as(f32, 232), (try rectOf(&kit, "Bag")).x);
    try kit.inject(.{ .kind = .gamepad_axis, .name = "leftx", .value = 1 });
    try kit.inject(.{ .kind = .gamepad_axis, .name = "rightx", .value = 1 });
    try kit.step(5);
    try kit.inject(.{ .kind = .gamepad_axis, .name = "leftx", .value = 0 });
    try kit.inject(.{ .kind = .gamepad_axis, .name = "rightx", .value = 0 });
    try kit.step(1);
    const held = try rectOf(&kit, "Bag");
    try expect(held.x > 270 and held.w > 440);
    try expectEqual(@as(f64, 0), count(&kit, "walked"));
    try expectEqual(@as(f64, 0), count(&kit, "looked"));
    try pad(&kit, "south");
    try expectEqual(held, try rectOf(&kit, "Bag"));
    try expect(!gameflow_ops.progressOf(kit.session).windows.isEmpty());
    // And it was no press on what is in it.
    try expectEqual(@as(f64, 0), count(&kit, "used"));
    try kit.inject(.{ .kind = .gamepad_axis, .name = "leftx", .value = 1 });
    try kit.step(3);
    try expectEqual(@as(f64, 3), count(&kit, "walked"));
    try expectEqual(held, try rectOf(&kit, "Bag"));
}

test "ops.window: one comes to stand at the window of another screen" {
    var kit = try open(&.{ "bag", "map" });
    defer kit.deinit();
    // Its right edge 5 px from the map's left one, its top 6 from the map's.
    try drag(&kit, "Bag", .{ 395, 94 });
    const bag = try rectOf(&kit, "Bag");
    const map = try rectOf(&kit, "Map");
    try expectEqual(map.x, bag.right());
    try expectEqual(map.y, bag.y);
}

test "ops.window: a script reads where a window is, puts it somewhere and puts it back" {
    var kit = try open(&.{"bag"});
    defer kit.deinit();
    try kit.expectLua("local at = zigame.ui.window('bag', 'Bag'); return at.x == 200 and at.y == 200 and at.w == 400 and at.h == 300 and at.locked == false", "true");
    try kit.expectLua("return zigame.ui.window('map', 'Map') == nil", "true");
    try kit.expectLua("return zigame.ui.window('bag', 'Use') == nil", "true");
    try kit.expectLua("return zigame.ui.set_window('bag', 'Bag', { x = 700, h = 500, locked = true })", "true");
    try expectEqual(Rect{ .x = 700, .y = 200, .w = 400, .h = 500 }, try rectOf(&kit, "Bag"));
    try expect(gameflow_ops.progressOf(kit.session).windows.get("bag", "Bag").?.is_locked);
    try kit.expectLua("return zigame.ui.set_window('bag', 'Bag')", "true");
    try expectEqual(Rect{ .x = 200, .y = 200, .w = 400, .h = 300 }, try rectOf(&kit, "Bag"));
    try expect(gameflow_ops.progressOf(kit.session).windows.isEmpty());
    try kit.expectLua("return zigame.ui.set_window('bag', 'Use', { x = 1 })", "false");
    // One whose screen is not up can still be put back.
    try drag(&kit, "Bag", .{ 100, 0 });
    try kit.session.ops().hideScreen(.{ .name = "bag" });
    try kit.step(2);
    try kit.expectLua("return zigame.ui.set_window('bag', 'Bag', nil)", "true");
    try kit.show("bag");
    try kit.step(2);
    try expectEqual(@as(f32, 200), (try rectOf(&kit, "Bag")).x);
}

test "ops.window: a recording is played with its windows where they were, and the player's own stay theirs" {
    var recording = try harness.Replay.init(allocator, .{ .project = "Windows" });
    defer recording.deinit();
    {
        var kit = try open(&.{"bag"});
        defer kit.deinit();
        try drag(&kit, "Bag", .{ 300, 100 });
        window_ops.record(kit.session, &recording);
    }
    const written = try recording.toOwnedText(allocator);
    defer allocator.free(written);
    try expect(std.mem.indexOf(u8, written, "\"windows\":[{\"screen\":\"bag\",\"window\":\"Bag\",\"offset\":[300,100]}]") != null);
    var again = try harness.replay.parse(allocator, written);
    defer again.deinit();

    var kit = try open(&.{"map"});
    defer kit.deinit();
    try drag(&kit, "Map", .{ 100, 0 });
    const before = try progressText(&kit);
    defer allocator.free(before);
    window_ops.playAgain(kit.session, &again);
    try kit.show("bag");
    try kit.step(2);
    try expectEqual(@as(f32, 500), (try rectOf(&kit, "Bag")).x);
    // What is dragged while it plays is the recording's.
    try drag(&kit, "Bag", .{ 50, 0 });
    try expectEqual(@as(f32, 550), (try rectOf(&kit, "Bag")).x);
    const after = try progressText(&kit);
    defer allocator.free(after);
    try expectEqualStrings(before, after);
}

/// The middle of the button that keeps clear of the window's edges.
fn healOf(kit: *Kit) ![2]f32 {
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(allocator);
    try kit.session.presentationNodes(kit.session.ui_width, kit.session.ui_height, &nodes);
    for (nodes.items) |node| {
        if (node.part == .none and std.mem.eql(u8, node.name, "Heal")) return .{ node.rect.x + node.rect.w / 2, node.rect.y + node.rect.h / 2 };
    }
    return error.NoSuchButton;
}

/// What the game has come to after a recording of two presses at `pressed`, the phone
/// turned half round between them.
fn endOf(kit: *Kit, pressed: [2][2]f32, edges: [2]layout.Edges) !u64 {
    var recording = try harness.Replay.init(allocator, .{ .project = "Windows", .scene = "scenes/main.json" });
    defer recording.deinit();
    var names: [harness.replay.max_initial_screens][]const u8 = @splat("");
    names[0] = "hud";
    try recording.setInitialScreens(names);
    recording.header.viewport = .{ 1920, 1080 };
    for (pressed, edges, [2]u64{ 0, 30 }) |at, covered, frame| {
        try recording.recordEdges(frame, covered);
        try recording.addInput(frame + 5, .{ .kind = .mouse_button, .name = "left", .phase = .press, .frames = 2, .x = at[0], .y = at[1] });
    }
    const written = try recording.toOwnedText(allocator);
    defer allocator.free(written);
    try kit.save("replays/phone.replay", written);
    const result = try kit.session.ops().replay(allocator, .{ .path = "replays/phone.replay", .until = 60 });
    defer Session.freeReplayResult(allocator, result);
    try expectEqual(@as(u32, 0), result.skipped_inputs);
    return result.final_digest;
}

test "ops.window: what a machine says is covered is kept clear of at once, and a phone's recording presses what was pressed" {
    var kit = try open(&.{"hud"});
    defer kit.deinit();
    const whole = try healOf(&kit);
    kit.session.setEdges(.{ 90, 0, 0, 40 });
    const upright = try healOf(&kit);
    try expectEqual([2]f32{ whole[0] + 90, whole[1] - 40 }, upright);
    // A picture of another size is of no phone at all.
    var small: std.ArrayList(layout.Node) = .empty;
    defer small.deinit(allocator);
    try kit.session.presentationNodes(1280, 720, &small);
    for (small.items) |node| {
        if (node.part == .none and std.mem.eql(u8, node.name, "Heal")) try expectEqual(@as(f32, 32), node.rect.x);
    }
    kit.session.setEdges(.{ 0, 0, 90, 40 });
    const turned = try healOf(&kit);
    try expectEqual([2]f32{ whole[0], whole[1] - 40 }, turned);

    // This machine's window is whole, and the recording says what the phone's was.
    kit.session.setEdges(@splat(0));
    const on_phone = try endOf(&kit, .{ .{ whole[0] + 170, whole[1] - 40 }, .{ whole[0] - 90, whole[1] - 40 } }, .{ .{ .left = 90, .bottom = 40 }, .{ .right = 90, .bottom = 40 } });
    try expectEqual(try endOf(&kit, .{ whole, whole }, .{ .{}, .{} }), on_phone);
    // Both presses were where only the phone has the button.
    try expect(on_phone != try endOf(&kit, .{ .{ whole[0] + 170, whole[1] - 40 }, .{ whole[0] - 90, whole[1] - 40 } }, .{ .{}, .{} }));
}

test "ops.window: a phone's recording is filmed with the phone's edges, and with the others once it was turned" {
    var kit = try open(&.{"hud"});
    defer kit.deinit();
    {
        var recording = try harness.Replay.init(allocator, .{ .project = "Windows", .scene = "scenes/main.json" });
        defer recording.deinit();
        recording.header.viewport = .{ 1920, 1080 };
        try recording.recordEdges(0, .{ .left = 90, .bottom = 40 });
        try recording.recordEdges(3, .{ .right = 90, .bottom = 40 });
        const written = try recording.toOwnedText(allocator);
        defer allocator.free(written);
        try kit.save("replays/turned.replay", written);
    }
    var film = try capture_ops.Run.open(kit.session, allocator, .{ .out = "film" }, "replays/turned.replay");
    defer film.close();
    try expectEqual(layout.Edges{ .left = 90, .bottom = 40 }, film.runner.screen_state.edges);
    for (0..4) |frame| {
        _ = film.feed(frame);
        try film.step();
    }
    try expectEqual(layout.Edges{ .right = 90, .bottom = 40 }, film.runner.screen_state.edges);
}

test "ops.window: for a player who asked for larger words a window goes with the hand, and what it has is pressed where it is drawn" {
    var kit = try open(&.{"bag"});
    defer kit.deinit();
    player_ops.setOption(kit.session, 1, .text_size, 1.5);
    try kit.step(1);
    try expectEqual(Rect{ .x = 300, .y = 300, .w = 600, .h = 450 }, try rectOf(&kit, "Bag"));
    try drag(&kit, "Bag", .{ 120, 60 });
    try expectEqual(Rect{ .x = 420, .y = 360, .w = 600, .h = 450 }, try rectOf(&kit, "Bag"));
    // A script still reads the pixels of its file.
    try kit.expectLua("local at = zigame.ui.window('bag', 'Bag'); return at.x == 280 and at.y == 240 and at.w == 400 and at.h == 300", "true");

    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(allocator);
    try kit.session.presentationNodes(1920, 1080, &nodes);
    const use = for (nodes.items) |node| {
        if (std.mem.eql(u8, node.name, "Use")) break node.rect;
    } else return error.NoButton;
    try expectEqual([2]f32{ 300, 90 }, .{ use.w, use.h });
    try click(&kit, .{ .x = use.right() - 4, .y = use.bottom() - 4, .w = 2, .h = 2 });
    try expectEqual(@as(f64, 1), count(&kit, "used"));
}

test "ops.window: in a narrow window that shows everything smaller a script reads and puts a window in the pixels of its file" {
    var kit = try Kit.initSized(&files, 390, 844);
    defer kit.deinit();
    // 1200 have to fit into 390: about three of the file's are one on the screen.
    try kit.session.ops().setTheme(.{ .json = "{\"min_width\":1200}" });
    try kit.show("bag");
    try kit.step(2);
    try kit.expectLua("local at = zigame.ui.window('bag', 'Bag'); return math.abs(at.x - 200) < 3 and math.abs(at.y - 200) < 3 and math.abs(at.w - 400) < 3 and math.abs(at.h - 300) < 3", "true");
    try kit.expectLua("return zigame.ui.set_window('bag', 'Bag', { x = 600 })", "true");
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(allocator);
    try kit.session.presentationNodes(390, 844, &nodes);
    const stands = for (nodes.items) |node| {
        if (node.kind == .panel and std.mem.eql(u8, node.name, "Bag")) break node.rect;
    } else return error.NoSuchWindow;
    try std.testing.expectApproxEqAbs(@as(f32, 195), stands.x, 1);
    try std.testing.expectApproxEqAbs(@as(f32, 130), stands.w, 1);
}
