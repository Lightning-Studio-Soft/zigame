//! What seldom happens to the screens of a game that plays, and happened.
const std = @import("std");
const components = @import("../components/mod.zig");
const kit_mod = @import("screen_test_kit.zig");
const ops_mod = @import("ops.zig");
const ui = @import("../ui/mod.zig");

const Kit = kit_mod.Kit;
const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

// ─── A screen's file open as the scene ───────────────────────────────────────

fn listFile(comptime name: []const u8, comptime items: []const u8) []const u8 {
    return "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"" ++ name ++ "\",\"components\":{\"Screen\":{}}}," ++
        "{\"id\":1,\"name\":\"Things\",\"parent\":0,\"components\":{\"List\":{\"items\":\"" ++ items ++ "\",\"size\":[400,900],\"row_height\":40}}}," ++
        "{\"id\":2,\"name\":\"Word\",\"parent\":1,\"components\":{\"Text\":{\"text\":\"{item.name}\",\"size\":[100,40],\"height_mode\":\"pixels\"}}}]}";
}
const design_files = [_]kit_mod.File{
    .{ .path = "ui/big.json", .text = listFile("Big", "data/big.json") },
    .{ .path = "ui/small.json", .text = listFile("Small", "data/small.json") },
    .{ .path = "data/big.json", .text =
    \\[{"name":"B1"},{"name":"B2"},{"name":"B3"},{"name":"B4"},{"name":"B5"},{"name":"B6"},{"name":"B7"},{"name":"B8"}]
    },
    .{ .path = "data/small.json", .text =
    \\[{"name":"S1"},{"name":"S2"}]
    },
};

fn wordsOf(session: *Session, buffer: []u8) ![]const u8 {
    var nodes: std.ArrayList(ui.layout.Node) = .empty;
    defer nodes.deinit(session.allocator);
    try session.presentationNodes(1920, 1080, &nodes);
    var writer: std.Io.Writer = .fixed(buffer);
    for (nodes.items) |*node| {
        if (!std.mem.eql(u8, node.name, "Word")) continue;
        if (writer.end != 0) try writer.writeByte(' ');
        try writer.writeAll(node.text);
    }
    return writer.buffered();
}

/// The allocator the editor and a shipped game run with, which gives the last freed piece out again.
const real_allocator = std.heap.smp_allocator;

test "ops.corner_cases: a screen's file opened after another one knows nothing of the first" {
    var kit = try Kit.init(&design_files);
    defer kit.deinit();
    try kit.session.ops().setPlayState(.stopped);
    try kit.session.ops().loadScene("ui/big.json");
    var buffer: [512]u8 = undefined;
    try expectEqualStrings("B1 B2 B3 B4 B5 B6 B7 B8", try wordsOf(kit.session, &buffer));
    try expect(kit.session.screen_state.own.lists.count() == 1);
    try kit.session.ops().loadScene("ui/small.json");
    try expectEqual(@as(usize, 0), kit.session.screen_state.own.lists.count());
}

test "ops.corner_cases: a hand on a window that a script takes down is empty at once" {
    var kit = try Kit.init(&drag_files);
    defer kit.deinit();
    try kit.show("bag");
    try kit.step(2);
    try pull(&kit);
    // The script took the window down in the frame that began the drag, and asked what is in the hand.
    try expect(!kit.shown("bag"));
    const holds = components.variables_mod.tableConst(&kit.session.world).?.get("holds").?;
    try expectEqualStrings("nothing", holds.getText());
}

const drag_files = [_]kit_mod.File{
    .{ .path = "scenes/main.json", .text = kit_mod.gameScene("\"Script\":{\"path\":\"scripts/game.lua\"},\"Variables\":{\"vars\":[{\"name\":\"holds\",\"kind\":\"text\",\"text\":\"\"}]}") },
    .{ .path = "scripts/game.lua", .text =
    \\function on_start()
    \\  zigame.ui.set_items("bag", { { id = 11, name = "Sword" }, { id = 12, name = "Boots" } })
    \\end
    \\local began = false
    \\zigame.on("ui_drag", function() began = true end)
    \\function on_update()
    \\  if not began then return end
    \\  began = false
    \\  zigame.ui.hide("bag")
    \\  local held = zigame.ui.carried()
    \\  zigame.vars.set("holds", held and (held.screen .. "/" .. held.widget) or "nothing")
    \\end
    },
    .{ .path = "ui/bag.json", .text = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Bag\",\"components\":{\"Screen\":{\"layer\":\"window\",\"pauses_world\":false," ++
        "\"captures_input\":false,\"interactive\":\"focus\"}}}," ++
        "{\"id\":1,\"name\":\"Things\",\"parent\":0,\"components\":{\"List\":{\"items\":\"bag\",\"select\":\"one\",\"anchor\":\"top_left\",\"pivot\":\"top_left\",\"offset\":[100,100],\"size\":[400,300],\"row_height\":60}," ++
        "\"Draggable\":{\"value\":\"{item.name}\"}}}," ++
        "{\"id\":2,\"name\":\"Words\",\"parent\":1,\"components\":{\"Text\":{\"text\":\"{item.name}\",\"size\":[100,40],\"height_mode\":\"pixels\"}}}]}" },
};

fn pull(kit: *Kit) !void {
    try kit.inject(.{ .kind = .mouse_move, .x = 300, .y = 130 });
    try kit.step(1);
    try kit.inject(.{ .kind = .mouse_button, .name = "left", .phase = .hold, .x = 300, .y = 130 });
    try kit.step(1);
    for ([_]f32{ 330, 900 }) |x| {
        try kit.inject(.{ .kind = .mouse_move, .x = x, .y = 130 });
        try kit.step(1);
    }
}

// ─── The same with the allocator a shipped program has ───────────────────────

test "ops.corner_cases: files opened one after the other show their own rows, with a real allocator" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path);
    const root = try std.fs.path.join(allocator, &.{ path[0..length], "game" });
    defer allocator.free(root);
    {
        var project = try Project.createWithOptions(allocator, root, "empty", "Screens", .{ .git = false });
        defer project.deinit();
        for (design_files) |file| try project.writeFile(file.path, file.text);
    }
    const session = try Session.open(real_allocator, std.testing.io, root);
    defer session.deinit();
    session.ui_width = 1920;
    session.ui_height = 1080;
    var wrong: usize = 0;
    for (0..60) |turn| {
        var buffer: [512]u8 = undefined;
        try session.ops().loadScene("ui/big.json");
        const big = try wordsOf(session, &buffer);
        if (!std.mem.eql(u8, big, "B1 B2 B3 B4 B5 B6 B7 B8")) {
            if (wrong == 0) std.debug.print("turn {d}: the big file shows \"{s}\"\n", .{ turn, big });
            wrong += 1;
        }
        try session.ops().loadScene("ui/small.json");
        const small = try wordsOf(session, &buffer);
        if (!std.mem.eql(u8, small, "S1 S2")) {
            if (wrong == 0) std.debug.print("turn {d}: the small file shows \"{s}\"\n", .{ turn, small });
            wrong += 1;
        }
    }
    try expectEqual(@as(usize, 0), wrong);
}
