const std = @import("std");
const api = @import("../ops/api.zig");
const server_mod = @import("server.zig");
const stub_ops = @import("stub_ops.zig");
const toggles = @import("../debug_draw/toggles.zig");
const Server = server_mod.Server;
const StubOps = stub_ops.StubOps;

test "project metadata crosses MCP with validation reset and play support" {
    var harness = try Harness.start();
    defer harness.stop();
    try harness.stub.ops().setPlayState(.playing);
    const written = try harness.callTool("set_metadata_settings", "{\"settings\":{\"version\":\"1.2\",\"author\":\"Moon Studio\"}}");
    try std.testing.expect((try written.field(&.{"result"})).object.get("isError") == null);
    const read = try harness.resultTextJson(try harness.callTool("get_metadata_settings", "{}"));
    try std.testing.expectEqualStrings("1.2", read.object.get("version").?.string);
    try std.testing.expectEqualStrings("Moon Studio", read.object.get("author").?.string);
    const invalid = try harness.callTool("set_metadata_settings", "{\"settings\":{\"version\":\"1..2\"}}");
    try std.testing.expect((try invalid.field(&.{ "result", "isError" })).bool);
    _ = try harness.callTool("set_metadata_settings", "{\"settings\":{\"author\":null,\"version\":null}}");
    const reset = try harness.resultTextJson(try harness.callTool("get_metadata_settings", "{}"));
    try std.testing.expectEqualStrings("0.0.0", reset.object.get("version").?.string);
    try std.testing.expectEqualStrings("", reset.object.get("author").?.string);
}

test "camera views cross MCP: list, set, a screenshot that names one, and delete" {
    var harness = try Harness.start();
    defer harness.stop();
    const empty = try harness.resultTextJson(try harness.callTool("list_camera_bookmarks", "{}"));
    try std.testing.expectEqual(@as(usize, 0), empty.array.items.len);
    const written = try harness.callTool("set_camera_bookmark", "{\"slot\":2,\"name\":\"Tower\",\"position\":[0,10,20],\"look_at\":[0,0,0]}");
    try std.testing.expect((try written.field(&.{"result"})).object.get("isError") == null);
    const listed = try harness.resultTextJson(try harness.callTool("list_camera_bookmarks", "{}"));
    try std.testing.expectEqual(@as(usize, 1), listed.array.items.len);
    try std.testing.expectEqualStrings("Tower", listed.array.items[0].object.get("name").?.string);

    // `camera` names a saved view (or a slot); one nobody saved is NotFound.
    // Into the harness's own directory, never the working directory.
    const path = try harness.tmpPath("view.png");
    const by_name = try std.fmt.allocPrint(harness.arena(), "{{\"path\":\"{s}\",\"camera\":\"Tower\"}}", .{path});
    const shot = try harness.callTool("screenshot", by_name);
    try std.testing.expect((try shot.field(&.{"result"})).object.get("isError") == null);
    try std.testing.expectEqualStrings("Tower", (try harness.resultTextJson(shot)).object.get("camera").?.string);
    const by_number = try std.fmt.allocPrint(harness.arena(), "{{\"path\":\"{s}\",\"camera\":\"2\"}}", .{path});
    const by_slot = try harness.callTool("screenshot", by_number);
    try std.testing.expect((try by_slot.field(&.{"result"})).object.get("isError") == null);
    const nobody = try std.fmt.allocPrint(harness.arena(), "{{\"path\":\"{s}\",\"camera\":\"drone\"}}", .{path});
    const unknown = try harness.callTool("screenshot", nobody);
    try std.testing.expect((try unknown.field(&.{ "result", "isError" })).bool);

    const invalid = try harness.callTool("set_camera_bookmark", "{\"slot\":3}");
    try std.testing.expect((try invalid.field(&.{ "result", "isError" })).bool);
    const no_slot = try harness.callTool("set_camera_bookmark", "{\"name\":\"Nope\"}");
    _ = try no_slot.field(&.{"error"});

    _ = try harness.callTool("delete_camera_bookmark", "{\"bookmark\":\"tower\"}");
    const after = try harness.resultTextJson(try harness.callTool("list_camera_bookmarks", "{}"));
    try std.testing.expectEqual(@as(usize, 0), after.array.items.len);
}

test "a path-traced screenshot too large to wait for is answered with the command that makes it" {
    var harness = try Harness.start();
    defer harness.stop();
    _ = try harness.callTool("set_camera_bookmark", "{\"slot\":4,\"name\":\"The tower\",\"position\":[0,10,20],\"look_at\":[0,0,0]}");
    const cases = [_]struct { width: u32, height: u32, samples: u32, made: bool }{
        .{ .width = 1920, .height = 1080, .samples = 256, .made = true },
        .{ .width = 1280, .height = 720, .samples = 512, .made = true },
        .{ .width = 1280, .height = 720, .samples = 1024, .made = false },
        .{ .width = 3840, .height = 2160, .samples = 64, .made = true },
        .{ .width = 8192, .height = 8192, .samples = 1, .made = false },
    };
    for (cases) |case| {
        const arguments = try std.fmt.allocPrint(harness.arena(), "{{\"path\":\"{s}\",\"camera\":\"{s}\",\"width\":{d},\"height\":{d},\"path_traced\":{d}}}", .{ try harness.tmpPath("traced.png"), if (case.made) "The moat" else "the tower", case.width, case.height, case.samples });
        const answer = try harness.callTool("screenshot", arguments);
        if (case.made) {
            // Nobody saved such a view: the op was asked, and says so.
            try std.testing.expect((try answer.field(&.{ "result", "isError" })).bool);
            continue;
        }
        const told = (try answer.field(&.{ "error", "message" })).string;
        const command = try std.fmt.allocPrint(harness.arena(), "zigame screenshot . --size {d}x{d} --path-traced={d} --camera 4", .{ case.width, case.height, case.samples });
        errdefer std.debug.print("answered: {s}\n", .{told});
        try std.testing.expect(std.mem.indexOf(u8, told, command) != null);
        // What would do instead.
        try std.testing.expect(std.mem.indexOf(u8, told, if (case.height == 720) "651 paths a pixel" else "3840x2160") != null);
    }
}

test "a saved view's name stays out of the command that is suggested, whatever a stranger's project calls it" {
    var harness = try Harness.start();
    defer harness.stop();
    for ([_][]const u8{ "a\\\"; rm x; \\\"", "$(rm x)", "`rm x`", "a' & rm x & '", "The tower" }, 1..) |name, slot| {
        const written = try harness.callTool("set_camera_bookmark", try std.fmt.allocPrint(harness.arena(), "{{\"slot\":{d},\"name\":\"{s}\",\"position\":[0,10,20],\"look_at\":[0,0,0]}}", .{ slot, name }));
        try std.testing.expect((try written.field(&.{"result"})).object.get("isError") == null);
        // By its name and by its slot.
        for ([_][]const u8{ name, try std.fmt.allocPrint(harness.arena(), "{d}", .{slot}) }) |camera| {
            const answer = try harness.callTool("screenshot", try std.fmt.allocPrint(harness.arena(), "{{\"camera\":\"{s}\",\"width\":1280,\"height\":720,\"path_traced\":1024}}", .{camera}));
            const told = (try answer.field(&.{ "error", "message" })).string;
            errdefer std.debug.print("answered: {s}\n", .{told});
            const command = try std.fmt.allocPrint(harness.arena(), "zigame screenshot . --size 1280x720 --path-traced=1024 --camera {d}", .{slot});
            try std.testing.expect(std.mem.endsWith(u8, told, command));
            try std.testing.expect(std.mem.indexOf(u8, told, "rm x") == null);
        }
    }
    // Nobody saved such a view: no command, and no picture that takes minutes.
    const answer = try harness.callTool("screenshot", "{\"camera\":\"The moat\",\"width\":1280,\"height\":720,\"path_traced\":1024}");
    const told = (try answer.field(&.{ "error", "message" })).string;
    try std.testing.expect(std.mem.indexOf(u8, told, "list_camera_bookmarks") != null and std.mem.indexOf(u8, told, "zigame screenshot") == null);
}

test "tag colours cross MCP: list, set, refuse, back to automatic; select takes a filter" {
    var harness = try Harness.start();
    defer harness.stop();
    const empty = try harness.resultTextJson(try harness.callTool("list_tag_colors", "{}"));
    try std.testing.expectEqual(@as(usize, 0), empty.array.items.len);

    const written = try harness.callTool("set_tag_color", "{\"tag\":\"enemy\",\"color\":\"Red\"}");
    try std.testing.expect((try written.field(&.{"result"})).object.get("isError") == null);
    const listed = try harness.resultTextJson(try harness.callTool("list_tag_colors", "{}"));
    try std.testing.expectEqual(@as(usize, 1), listed.array.items.len);
    const row = listed.array.items[0].object;
    try std.testing.expectEqualStrings("enemy", row.get("tag").?.string);
    try std.testing.expectEqualStrings("red", row.get("color").?.string);
    try std.testing.expectEqualStrings("#e87070", row.get("hex").?.string);
    try std.testing.expect(row.get("saved").?.bool);

    const invalid = try harness.callTool("set_tag_color", "{\"tag\":\"enemy\",\"color\":\"chartreuse\"}");
    try std.testing.expect((try invalid.field(&.{ "result", "isError" })).bool);
    const no_tag = try harness.callTool("set_tag_color", "{\"color\":\"red\"}");
    _ = try no_tag.field(&.{"error"});

    _ = try harness.callTool("set_tag_color", "{\"tag\":\"enemy\",\"color\":null}");
    const after = try harness.resultTextJson(try harness.callTool("list_tag_colors", "{}"));
    try std.testing.expectEqual(@as(usize, 0), after.array.items.len);

    // `select` with the tree's filter instead of a list of ids.
    const by_name = try harness.callTool("select", "{\"filter\":\"crate\"}");
    try std.testing.expect((try by_name.field(&.{"result"})).object.get("isError") == null);
    const selection = try harness.resultTextJson(try harness.callTool("get_selection", "{}"));
    try std.testing.expectEqual(@as(usize, 1), selection.object.get("entities").?.array.items.len);
    try std.testing.expectEqualStrings("Crate", selection.object.get("entities").?.array.items[0].object.get("name").?.string);
    const both = try harness.callTool("select", "{\"filter\":\"crate\",\"entities\":[1]}");
    _ = try both.field(&.{"error"});
}

test "debug draw crosses MCP: get, show and hide over what is on, only, a refusal, and the screenshot's debug" {
    var harness = try Harness.start();
    defer harness.stop();
    const start = try harness.resultTextJson(try harness.callTool("get_debug_draw", "{}"));
    try std.testing.expectEqual(@as(usize, 0), start.object.get("on").?.array.items.len);
    // Every layer is listed, with what it draws.
    const listed = start.object.get("layers").?.array.items;
    try std.testing.expectEqual(@import("../debug_draw/toggles.zig").layer_count, listed.len);
    try std.testing.expectEqualStrings("colliders", listed[0].object.get("name").?.string);
    try std.testing.expect(listed[0].object.get("draws").?.string.len > 0);

    const shown = try harness.resultTextJson(try harness.callTool("set_debug_draw", "{\"show\":[\"colliders\",\"contacts\"]}"));
    try std.testing.expectEqual(@as(usize, 2), shown.object.get("on").?.array.items.len);
    const hidden = try harness.resultTextJson(try harness.callTool("set_debug_draw", "{\"hide\":[\"colliders\"]}"));
    try std.testing.expectEqualStrings("contacts", hidden.object.get("on").?.array.items[0].string);
    const every = try harness.resultTextJson(try harness.callTool("set_debug_draw", "{\"only\":[\"all\"]}"));
    try std.testing.expectEqual(@import("../debug_draw/toggles.zig").layer_count, every.object.get("on").?.array.items.len);
    const cleared = try harness.resultTextJson(try harness.callTool("set_debug_draw", "{\"only\":[]}"));
    try std.testing.expectEqual(@as(usize, 0), cleared.object.get("on").?.array.items.len);
    // A word that is not a layer is the caller's mistake, said by name.
    const typo = try harness.callTool("set_debug_draw", "{\"show\":[\"coliders\"]}");
    try namesEveryLayer((try typo.field(&.{ "error", "message" })).string);

    // The screenshot says which layers its picture carries: its own…
    const path = try harness.tmpPath("debug.png");
    const asked = try std.fmt.allocPrint(harness.arena(), "{{\"path\":\"{s}\",\"debug\":\"colliders,triggers\"}}", .{path});
    const own = try harness.resultTextJson(try harness.callTool("screenshot", asked));
    try std.testing.expectEqualStrings("colliders,triggers", own.object.get("debug").?.string);
    // …or, naming none, what is on for the person…
    _ = try harness.callTool("set_debug_draw", "{\"show\":[\"waypoints\"]}");
    const plain = try std.fmt.allocPrint(harness.arena(), "{{\"path\":\"{s}\"}}", .{path});
    const theirs = try harness.resultTextJson(try harness.callTool("screenshot", plain));
    try std.testing.expectEqualStrings("waypoints", theirs.object.get("debug").?.string);
    // …and "none" carries no lines at all.
    const nothing = try std.fmt.allocPrint(harness.arena(), "{{\"path\":\"{s}\",\"debug\":\"none\"}}", .{path});
    const bare = try harness.resultTextJson(try harness.callTool("screenshot", nothing));
    try std.testing.expect(bare.object.get("debug") == null);
    const wrong = try std.fmt.allocPrint(harness.arena(), "{{\"path\":\"{s}\",\"debug\":\"colliders,gizmo\"}}", .{path});
    try namesEveryLayer((try (try harness.callTool("screenshot", wrong)).field(&.{ "error", "message" })).string);
}

test "a view of what a picture costs crosses MCP: read, shown, a name that is none, and a screenshot of one says what it shows" {
    const views = @import("../debug_draw/views.zig");
    var harness = try Harness.start();
    defer harness.stop();
    const start = try harness.resultTextJson(try harness.callTool("get_debug_draw", "{}"));
    try std.testing.expectEqualStrings("none", start.object.get("view").?.string);
    const listed = start.object.get("views").?.array.items;
    try std.testing.expectEqual(views.View.all.len, listed.len);
    for (views.View.all, listed) |view, name| try std.testing.expectEqualStrings(@tagName(view), name.string);

    // With layers or alone: what is not named stays as it is.
    const shown = try harness.resultTextJson(try harness.callTool("set_debug_draw", "{\"show\":[\"colliders\"],\"view\":\"overdraw\"}"));
    try std.testing.expectEqualStrings("overdraw", shown.object.get("view").?.string);
    const more = try harness.resultTextJson(try harness.callTool("set_debug_draw", "{\"show\":[\"contacts\"]}"));
    try std.testing.expectEqualStrings("overdraw", more.object.get("view").?.string);
    // A view there is not changes nothing, the layers of the same call neither.
    const typo = try harness.callTool("set_debug_draw", "{\"only\":[],\"view\":\"overdrawn\"}");
    try std.testing.expect(std.mem.find(u8, (try typo.field(&.{ "error", "message" })).string, views.names) != null);
    const over = try harness.resultTextJson(try harness.callTool("set_debug_draw", "{\"view\":\"none\"}"));
    try std.testing.expectEqualStrings("none", over.object.get("view").?.string);
    try std.testing.expectEqual(@as(usize, 2), over.object.get("on").?.array.items.len);

    // A screenshot is of the game unless it names one, whatever is shown.
    _ = try harness.callTool("set_debug_draw", "{\"view\":\"lights\"}");
    const path = try harness.tmpPath("view.png");
    const plain = try std.fmt.allocPrint(harness.arena(), "{{\"path\":\"{s}\"}}", .{path});
    const game = try harness.resultTextJson(try harness.callTool("screenshot", plain));
    for ([_][]const u8{ "view", "says", "next", "colors" }) |field| try std.testing.expect(game.object.get(field) == null);
    const asked = try std.fmt.allocPrint(harness.arena(), "{{\"path\":\"{s}\",\"view\":\"hidden\"}}", .{path});
    const view = try harness.resultTextJson(try harness.callTool("screenshot", asked));
    try std.testing.expectEqualStrings("hidden", view.object.get("view").?.string);
    try std.testing.expectEqualStrings("Nothing hides another thing here: no Occluder is in view.", view.object.get("says").?.string);
    try std.testing.expectEqualStrings(views.advice.hidden, view.object.get("next").?.string);
    try std.testing.expectEqual(@as(usize, 1), view.object.get("colors").?.array.items.len);
    const wrong = try std.fmt.allocPrint(harness.arena(), "{{\"path\":\"{s}\",\"view\":\"wireframe\"}}", .{path});
    try std.testing.expect(std.mem.find(u8, (try (try harness.callTool("screenshot", wrong)).field(&.{ "error", "message" })).string, views.names) != null);
}

/// A refused layer name is answered with every name there is — the crowd's
/// `flow_field` too, not the eight the message was first written with.
fn namesEveryLayer(message: []const u8) !void {
    for (std.meta.tags(toggles.Layer)) |layer| {
        if (std.mem.indexOf(u8, message, @tagName(layer)) == null) {
            std.debug.print("\"{s}\" does not name the {s} layer\n", .{ message, @tagName(layer) });
            return error.LayerNotNamed;
        }
    }
}

test "snap settings cross MCP with validation, reset and play support" {
    var harness = try Harness.start();
    defer harness.stop();
    const defaults = try harness.resultTextJson(try harness.callTool("get_snap_settings", "{}"));
    try expectNumber(0.5, defaults.object.get("grid").?);
    try harness.stub.ops().setPlayState(.playing);
    const written = try harness.callTool("set_snap_settings", "{\"settings\":{\"grid\":0.25,\"angle_degrees\":45}}");
    try std.testing.expect((try written.field(&.{"result"})).object.get("isError") == null);
    const read = try harness.resultTextJson(try harness.callTool("get_snap_settings", "{}"));
    try expectNumber(0.25, read.object.get("grid").?);
    try expectNumber(45, read.object.get("angle_degrees").?);
    const invalid = try harness.callTool("set_snap_settings", "{\"settings\":{\"grid\":0}}");
    try std.testing.expect((try invalid.field(&.{ "result", "isError" })).bool);
    const missing = try harness.callTool("set_snap_settings", "{}");
    // No `settings` at all is a malformed call: a JSON-RPC error, not a save.
    _ = try missing.field(&.{"error"});
    _ = try harness.callTool("set_snap_settings", "{\"settings\":{\"angle_degrees\":null}}");
    const reset = try harness.resultTextJson(try harness.callTool("get_snap_settings", "{}"));
    try expectNumber(15, reset.object.get("angle_degrees").?);
    try expectNumber(0.25, reset.object.get("grid").?);
}

test "the environment crosses MCP: a preset, fields, a refusal, and reading it back" {
    var harness = try Harness.start();
    defer harness.stop();
    const before = try harness.resultTextJson(try harness.callTool("get_environment", "{}"));
    try std.testing.expect(before.object.get("environment").? == .null);

    const sunset = try harness.callTool("set_environment", "{\"preset\":\"sunset\",\"environment\":{\"fog\":\"linear\",\"fog_end\":60}}");
    try std.testing.expect((try sunset.field(&.{"result"})).object.get("isError") == null);
    const read = try harness.resultTextJson(try harness.callTool("get_environment", "{}"));
    const fields = read.object.get("environment").?.object;
    try std.testing.expectEqualStrings("gradient", fields.get("sky").?.string);
    try std.testing.expectEqualStrings("linear", fields.get("fog").?.string);
    try expectNumber(60, fields.get("fog_end").?);
    // The sunset sun is low: its light travels almost level.
    const direction = read.object.get("sun").?.object.get("direction").?.array.items;
    try std.testing.expect(@abs(direction[1].float) < 0.2);

    // An unknown preset and a bad value are tool errors, and change nothing.
    const unknown = try harness.callTool("set_environment", "{\"preset\":\"dawn\"}");
    try std.testing.expect((try unknown.field(&.{ "result", "isError" })).bool);
    const bad = try harness.callTool("set_environment", "{\"environment\":{\"fog_density\":-1}}");
    try std.testing.expect((try bad.field(&.{ "result", "isError" })).bool);
    const after = try harness.resultTextJson(try harness.callTool("get_environment", "{}"));
    try std.testing.expectEqualStrings("linear", after.object.get("environment").?.object.get("fog").?.string);
    // The weather is the same tool's.
    const rain = try harness.callTool("set_environment", "{\"weather\":{\"kind\":\"rain\"}}");
    try std.testing.expect((try rain.field(&.{"result"})).object.get("isError") == null);
    const wet = try harness.resultTextJson(try harness.callTool("get_environment", "{}"));
    try std.testing.expectEqualStrings("rain", wet.object.get("weather").?.object.get("weather").?.object.get("kind").?.string);
    // Nothing to set is a malformed call.
    const empty = try harness.callTool("set_environment", "{}");
    _ = try empty.field(&.{"error"});
}

test "a weather in a scene that has no sky to draw it is answered with what is missing" {
    var harness = try Harness.start();
    defer harness.stop();
    const rain = try harness.callTool("set_environment", "{\"weather\":{\"kind\":\"rain\"}}");
    const said = (try rain.field(&.{ "result", "content", "0", "text" })).string;
    errdefer std.debug.print("set_environment, weather alone and no Environment: {s}\n", .{said});
    try std.testing.expect(std.mem.find(u8, said, "no Environment") != null);
}

/// A JSON number as f64, whichever spelling the writer chose (`45` parses as
/// an integer, `0.25` as a float).
fn expectNumber(expected: f64, value: std.json.Value) !void {
    const actual: f64 = switch (value) {
        .integer => |whole| @floatFromInt(whole),
        .float => |real| real,
        else => return error.NotANumber,
    };
    try std.testing.expectApproxEqAbs(expected, actual, 1e-6);
}

test "project rendering settings cross MCP with validation reset and play support" {
    var harness = try Harness.start();
    defer harness.stop();
    try harness.stub.ops().setPlayState(.playing);
    const written = try harness.callTool("set_rendering_settings", "{\"settings\":{\"post_process\":{\"exposure\":1.5,\"fxaa\":true}}}");
    try std.testing.expect((try written.field(&.{"result"})).object.get("isError") == null);
    const read = try harness.resultTextJson(try harness.callTool("get_rendering_settings", "{}"));
    try std.testing.expectEqual(@as(f64, 1.5), read.object.get("post_process").?.object.get("exposure").?.float);
    try std.testing.expect(read.object.get("post_process").?.object.get("fxaa").?.bool);
    const invalid = try harness.callTool("set_rendering_settings", "{\"settings\":{\"post_process\":{\"bloom\":-1}}}");
    try std.testing.expect((try invalid.field(&.{ "result", "isError" })).bool);
    _ = try harness.callTool("set_rendering_settings", "{\"settings\":{\"post_process\":null}}");
    const reset = try harness.resultTextJson(try harness.callTool("get_rendering_settings", "{}"));
    try std.testing.expect(reset.object.get("post_process").? == .null);
    // How much the textures may take: said before anybody set it, and set alone.
    try std.testing.expectEqual(@as(i64, 2048), reset.object.get("textures").?.object.get("budget_mb").?.integer);
    _ = try harness.callTool("set_rendering_settings", "{\"settings\":{\"textures\":{\"budget_mb\":1536}}}");
    const smaller = try harness.resultTextJson(try harness.callTool("get_rendering_settings", "{}"));
    try std.testing.expectEqual(@as(i64, 1536), smaller.object.get("textures").?.object.get("budget_mb").?.integer);
    try std.testing.expect(smaller.object.get("textures").?.object.get("streaming").?.bool);
    const none = try harness.callTool("set_rendering_settings", "{\"settings\":{\"textures\":{\"budget_mb\":0}}}");
    try std.testing.expect((try none.field(&.{ "result", "isError" })).bool);
}

test "project audio settings cross MCP and refuse malformed gains and active play" {
    var harness = try Harness.start();
    defer harness.stop();
    const written = try harness.callTool("set_audio_settings", "{\"settings\":{\"buses\":{\"ambience\":0.25}}}");
    try std.testing.expect((try written.field(&.{"result"})).object.get("isError") == null);
    const read = try harness.resultTextJson(try harness.callTool("get_audio_settings", "{}"));
    try std.testing.expectEqual(@as(f64, 0.25), read.object.get("buses").?.object.get("ambience").?.float);
    const invalid = try harness.callTool("set_audio_settings", "{\"settings\":{\"buses\":{\"master\":-1}}}");
    try std.testing.expect((try invalid.field(&.{ "result", "isError" })).bool);
    _ = try harness.callTool("set_audio_settings", "{\"settings\":{\"buses\":{\"ambience\":null}}}");
    const removed = try harness.resultTextJson(try harness.callTool("get_audio_settings", "{}"));
    try std.testing.expect(removed.object.get("buses").?.object.get("ambience") == null);
    try harness.stub.ops().setPlayState(.playing);
    const refused = try harness.callTool("set_audio_settings", "{\"settings\":{\"buses\":null}}");
    try std.testing.expect((try refused.field(&.{ "result", "isError" })).bool);
}

test "project physics settings cross MCP and refuse edits during active play" {
    var harness = try Harness.start();
    defer harness.stop();
    const written = try harness.callTool("set_physics_settings", "{\"settings\":{\"mode\":\"2d\",\"gravity\":[0,-3,0],\"collision\":{\"layers\":[\"player\"],\"ignore\":[[\"default\",\"player\"]]}}}");
    try std.testing.expect((try written.field(&.{"result"})).object.get("isError") == null);
    const read = try harness.resultTextJson(try harness.callTool("get_physics_settings", "{}"));
    try std.testing.expectEqualStrings("2d", read.object.get("mode").?.string);
    try std.testing.expectEqual(@as(i64, -3), read.object.get("gravity").?.array.items[1].integer);
    const invalid = try harness.callTool("set_physics_settings", "{\"settings\":{\"collision\":{\"layers\":[]}}}");
    try std.testing.expect((try invalid.field(&.{ "result", "isError" })).bool);
    try harness.stub.ops().setPlayState(.playing);
    const refused = try harness.callTool("set_physics_settings", "{\"settings\":{\"gravity\":[0,0,0]}}");
    try std.testing.expect((try refused.field(&.{ "result", "isError" })).bool);
    const message = try refused.field(&.{ "result", "content", "0", "text" });
    try std.testing.expect(std.mem.indexOf(u8, message.string, "PlayInProgress") != null);
}

test "window settings cross the MCP transport with partial updates and invalid-value errors" {
    var harness = try Harness.start();
    defer harness.stop();
    const written = try harness.callTool("set_window_settings", "{\"window\":{\"width\":800,\"title\":\"Moon game\",\"vsync\":false}}");
    try std.testing.expect((try written.field(&.{"result"})).object.get("isError") == null);
    const patched = try harness.callTool("set_window_settings", "{\"window\":{\"height\":600}}");
    try std.testing.expect((try patched.field(&.{"result"})).object.get("isError") == null);
    const rejected = try harness.callTool("set_window_settings", "{\"window\":{\"width\":0}}");
    try std.testing.expect((try rejected.field(&.{ "result", "isError" })).bool);
    const read = try harness.resultTextJson(try harness.callTool("get_window_settings", "{}"));
    try std.testing.expectEqual(@as(i64, 800), read.object.get("width").?.integer);
    try std.testing.expectEqual(@as(i64, 600), read.object.get("height").?.integer);
    try std.testing.expectEqualStrings("Moon game", read.object.get("title").?.string);
    try std.testing.expect(!read.object.get("vsync").?.bool);
}

test "play-mode changes: the list is a tool, Keep is a tool that refuses while playing, Discard is not one" {
    var harness = try Harness.start();
    defer harness.stop();
    const listed = try harness.resultTextJson(try harness.callTool("list_play_changes", "{}"));
    try std.testing.expect(!listed.object.get("playing").?.bool);
    try std.testing.expectEqual(@as(usize, 0), listed.object.get("changes").?.array.items.len);

    const nothing = try harness.callTool("keep_play_changes", "{}");
    try std.testing.expect((try nothing.field(&.{"result"})).object.get("isError") == null);
    const said = try nothing.field(&.{ "result", "content", "0", "text" });
    try std.testing.expect(std.mem.startsWith(u8, said.string, "Nothing to keep"));

    try harness.stub.ops().setPlayState(.playing);
    const refused = try harness.callTool("keep_play_changes", "{}");
    try std.testing.expect((try refused.field(&.{ "result", "isError" })).bool);
    const message = try refused.field(&.{ "result", "content", "0", "text" });
    try std.testing.expect(std.mem.indexOf(u8, message.string, "Stop it first") != null);

    // Discarding is the person's: there is no such tool to call.
    const unknown = try harness.callTool("discard_play_changes", "{}");
    try std.testing.expectEqual(@as(i64, -32602), try unknown.errorCode());
}

/// A stub-backed server on an ephemeral port plus an arena and a temp dir.
const Harness = struct {
    stub: *StubOps,
    server: *Server,
    arena_state: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,

    fn start() !Harness {
        return startWith(null);
    }

    /// Like `start`, with an `approve` handler attached to the server.
    fn startWith(approve: ?server_mod.ApproveHandler) !Harness {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer arena_state.deinit();
        const stub = try StubOps.create(std.testing.allocator, std.testing.io);
        errdefer stub.destroy();
        const server = try Server.start(std.testing.allocator, .{
            .port = 0,
            .io = std.testing.io,
            .approve = approve,
        }, stub.ops());
        return .{ .stub = stub, .server = server, .arena_state = arena_state, .tmp = tmp };
    }

    fn stop(self: *Harness) void {
        self.server.stop();
        self.stub.destroy();
        self.arena_state.deinit();
        self.tmp.cleanup();
    }

    fn arena(self: *Harness) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    fn tmpPath(self: *Harness, name: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.arena(), ".zig-cache/tmp/{s}/{s}", .{ &self.tmp.sub_path, name });
    }

    /// A raw HTTP exchange with the server.
    fn send(self: *Harness, body: ?[]const u8, options: SendOptions) !Reply {
        var client: std.http.Client = .{ .allocator = self.arena(), .io = std.testing.io };
        defer client.deinit();
        const url = try std.fmt.allocPrint(self.arena(), "http://127.0.0.1:{d}{s}", .{ self.server.port(), options.path });
        var headers: std.ArrayList(std.http.Header) = .empty;
        if (options.accept) |accept| try headers.append(self.arena(), .{ .name = "accept", .value = accept });
        try headers.appendSlice(self.arena(), options.extra_headers);
        var response: std.Io.Writer.Allocating = .init(self.arena());
        const result = try client.fetch(.{
            .location = .{ .url = url },
            .method = options.method,
            .payload = body,
            .keep_alive = false,
            .headers = .{ .content_type = if (options.content_type) |value| .{ .override = value } else .omit },
            .extra_headers = headers.items,
            .response_writer = &response.writer,
        });
        return .{ .status = result.status, .body = response.written() };
    }

    /// POSTs one JSON-RPC message and parses the reply.
    fn rpc(self: *Harness, body: []const u8) !Reply {
        var reply = try self.send(body, .{});
        if (reply.body.len > 0) {
            reply.json = try std.json.parseFromSliceLeaky(std.json.Value, self.arena(), reply.body, .{});
        }
        return reply;
    }

    /// `tools/call` with the given arguments JSON; returns the reply.
    fn callTool(self: *Harness, name: []const u8, arguments_json: []const u8) !Reply {
        const body = try std.fmt.allocPrint(
            self.arena(),
            "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}",
            .{ name, arguments_json },
        );
        return self.rpc(body);
    }

    /// The first text block of a tool result, parsed as JSON.
    fn resultTextJson(self: *Harness, reply: Reply) !std.json.Value {
        const text = try reply.field(&.{ "result", "content", "0", "text" });
        return std.json.parseFromSliceLeaky(std.json.Value, self.arena(), text.string, .{});
    }
};

const SendOptions = struct {
    method: std.http.Method = .POST,
    path: []const u8 = "/mcp",
    content_type: ?[]const u8 = "application/json",
    accept: ?[]const u8 = "application/json, text/event-stream",
    extra_headers: []const std.http.Header = &.{},
};

const Reply = struct {
    status: std.http.Status,
    body: []const u8,
    json: std.json.Value = .null,

    /// Walks `json` by object keys and array indices ("0").
    fn field(self: Reply, path: []const []const u8) !std.json.Value {
        var current = self.json;
        for (path) |segment| {
            current = switch (current) {
                .object => |object| object.get(segment) orelse return error.MissingField,
                .array => |array| array.items[try std.fmt.parseInt(usize, segment, 10)],
                else => return error.MissingField,
            };
        }
        return current;
    }

    fn errorCode(self: Reply) !i64 {
        return (try self.field(&.{ "error", "code" })).integer;
    }
};

const initialize_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"test\",\"version\":\"0\"}}}";

test "initialize negotiates the protocol version and advertises tools and resources" {
    var harness = try Harness.start();
    defer harness.stop();
    const reply = try harness.rpc(initialize_body);
    try std.testing.expectEqual(std.http.Status.ok, reply.status);
    try std.testing.expectEqual(1, (try reply.field(&.{"id"})).integer);
    try std.testing.expectEqualStrings("2025-06-18", (try reply.field(&.{ "result", "protocolVersion" })).string);
    try std.testing.expectEqual(false, (try reply.field(&.{ "result", "capabilities", "tools", "listChanged" })).bool);
    try std.testing.expect((try reply.field(&.{ "result", "capabilities", "resources" })) == .object);
    try std.testing.expectEqualStrings("zigame", (try reply.field(&.{ "result", "serverInfo", "name" })).string);
    try std.testing.expectEqualStrings(server_mod.version, (try reply.field(&.{ "result", "serverInfo", "version" })).string);
    try std.testing.expect((try reply.field(&.{ "result", "instructions" })).string.len > 0);

    const older = try harness.rpc("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-03-26\"}}");
    try std.testing.expectEqualStrings("2025-03-26", (try older.field(&.{ "result", "protocolVersion" })).string);
    const unknown = try harness.rpc("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"1.0\"}}");
    try std.testing.expectEqualStrings("2025-06-18", (try unknown.field(&.{ "result", "protocolVersion" })).string);
}

test "notifications are accepted with 202 and no body" {
    var harness = try Harness.start();
    defer harness.stop();
    const reply = try harness.send("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", .{});
    try std.testing.expectEqual(std.http.Status.accepted, reply.status);
    try std.testing.expectEqual(0, reply.body.len);
    const response = try harness.send("{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{}}", .{});
    try std.testing.expectEqual(std.http.Status.accepted, response.status);
}

test "ping answers with an empty result and the MCP-Protocol-Version header is honoured" {
    var harness = try Harness.start();
    defer harness.stop();
    const reply = try harness.rpc("{\"jsonrpc\":\"2.0\",\"id\":\"p1\",\"method\":\"ping\"}");
    try std.testing.expectEqual(std.http.Status.ok, reply.status);
    try std.testing.expectEqualStrings("p1", (try reply.field(&.{"id"})).string);
    try std.testing.expectEqual(0, (try reply.field(&.{"result"})).object.count());

    const versioned = try harness.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}", .{
        .extra_headers = &.{.{ .name = "MCP-Protocol-Version", .value = "2025-06-18" }},
    });
    try std.testing.expectEqual(std.http.Status.ok, versioned.status);
    const rejected = try harness.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}", .{
        .extra_headers = &.{.{ .name = "MCP-Protocol-Version", .value = "1999-01-01" }},
    });
    try std.testing.expectEqual(std.http.Status.bad_request, rejected.status);
}

test "the prefab tools cross MCP: list, instantiate, make, apply and revert" {
    var harness = try Harness.start();
    defer harness.stop();
    const listed = try harness.resultTextJson(try harness.callTool("list_prefabs", "{}"));
    try std.testing.expectEqualStrings("prefabs/crate.json", listed.array.items[0].object.get("path").?.string);
    try std.testing.expectEqual(@as(i64, 0), listed.array.items[0].object.get("in_scene").?.integer);

    const placed = try harness.resultTextJson(try harness.callTool("instantiate", "{\"path\":\"prefabs/crate.json\",\"position\":[1,2,3],\"name\":\"Box\"}"));
    const entity = placed.object.get("entity").?.integer;
    const detail = try harness.stub.ops().getEntity(harness.arena(), @intCast(entity));
    try std.testing.expectEqualStrings("Box", detail.name);
    try std.testing.expect(std.mem.indexOf(u8, detail.components_json, "[1,2,3]") != null);
    const recount = try harness.resultTextJson(try harness.callTool("list_prefabs", "{}"));
    try std.testing.expectEqual(@as(i64, 1), recount.array.items[0].object.get("in_scene").?.integer);
    // `standing`: the position is a point on a surface, and the crate stands on it.
    const stood = try harness.resultTextJson(try harness.callTool("instantiate", "{\"path\":\"prefabs/crate.json\",\"position\":[0,0,0],\"standing\":true}"));
    const stood_detail = try harness.stub.ops().getEntity(harness.arena(), @intCast(stood.object.get("entity").?.integer));
    try std.testing.expect(std.mem.indexOf(u8, stood_detail.components_json, "[0,0.5,0]") != null);

    const made = try harness.resultTextJson(try harness.callTool("make_prefab", "{\"entity\":1,\"path\":\"prefabs/lamp.json\"}"));
    try std.testing.expectEqualStrings("prefabs/lamp.json", made.object.get("prefab").?.string);
    try std.testing.expectEqual(@as(i64, 1), made.object.get("instance").?.integer);

    const applied = try harness.callTool("apply_prefab", try std.fmt.allocPrint(harness.arena(), "{{\"entity\":{d}}}", .{entity}));
    try std.testing.expect((try applied.field(&.{"result"})).object.get("isError") == null);
    const reverted = try harness.callTool("revert_overrides", try std.fmt.allocPrint(harness.arena(), "{{\"entity\":{d},\"component\":\"Transform\",\"field\":\"position\"}}", .{entity}));
    try std.testing.expect((try reverted.field(&.{"result"})).object.get("isError") == null);
    // A field without its component is a malformed call.
    const lonely = try harness.callTool("revert_overrides", "{\"entity\":1,\"field\":\"position\"}");
    _ = try lonely.field(&.{"error"});
    // A prefab that is not there is the tool's error, not the protocol's.
    const missing = try harness.callTool("instantiate", "{\"path\":\"prefabs/nope.json\"}");
    try std.testing.expect((try missing.field(&.{ "result", "isError" })).bool);
}

test "tools/list is generated from the api.tools table" {
    var harness = try Harness.start();
    defer harness.stop();
    const reply = try harness.rpc("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}");
    try std.testing.expectEqual(std.http.Status.ok, reply.status);
    const listed = (try reply.field(&.{ "result", "tools" })).array.items;
    try std.testing.expectEqual(api.tools.len, listed.len);
    for (api.tools, listed) |expected, actual| {
        try std.testing.expectEqualStrings(expected.name, actual.object.get("name").?.string);
        try std.testing.expectEqualStrings(expected.description, actual.object.get("description").?.string);
        const schema = try std.json.Stringify.valueAlloc(harness.arena(), actual.object.get("inputSchema").?, .{});
        try std.testing.expectEqualStrings(expected.input_schema, schema);
        const annotations = actual.object.get("annotations").?.object;
        try std.testing.expectEqual(!expected.mutates, annotations.get("readOnlyHint").?.bool);
        try std.testing.expectEqual(expected.requires_user_interaction, annotations.get("destructiveHint").?.bool);
        try std.testing.expectEqual(expected.requires_user_interaction, asksForPerson(actual));
    }
}

/// Whether a listed tool carries the mark that only a person may answer it.
fn asksForPerson(tool: std.json.Value) bool {
    const meta = tool.object.get("_meta") orelse return false;
    const mark = meta.object.get("anthropic/requiresUserInteraction") orelse return false;
    return mark.bool;
}

test "the editor's own agent, whose approvals are the editor's cards, is listed no tool that requires user interaction" {
    // Claude Code 2.1.322 refuses such a tool outright under
    // --permission-prompt-tool, which is how the editor hosts it: "MCP tool
    // requires user interaction; not supported via --permission-prompt-tool"
    // (run 6, 2026-11-13, on blender_run). In the editor the card IS the
    // person's interaction, so the connection that says so
    // (`x-zigame-approvals: card`, the editor's --mcp-config) is listed the
    // tools without the mark; destructiveHint stays.
    var approver: FakeApprover = .{};
    defer approver.deinit();
    var harness = try Harness.startWith(approver.handler());
    defer harness.stop();
    const list = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}";
    var by_card = try harness.send(list, .{ .extra_headers = &.{.{ .name = "x-zigame-approvals", .value = "card" }} });
    by_card.json = try std.json.parseFromSliceLeaky(std.json.Value, harness.arena(), by_card.body, .{});
    const plain_list = try harness.rpc(list);
    for ((try by_card.field(&.{ "result", "tools" })).array.items, (try plain_list.field(&.{ "result", "tools" })).array.items, api.tools) |carded, plain, expected| {
        try std.testing.expect(!asksForPerson(carded));
        try std.testing.expectEqual(expected.requires_user_interaction, carded.object.get("annotations").?.object.get("destructiveHint").?.bool);
        // Any other client, the person's own `claude` in the folder, keeps the mark.
        try std.testing.expectEqual(expected.requires_user_interaction, asksForPerson(plain));
    }

    // A server with no card behind it (`zigame mcp`) keeps the mark whatever the header says.
    var headless = try Harness.start();
    defer headless.stop();
    var claimed = try headless.send(list, .{ .extra_headers = &.{.{ .name = "x-zigame-approvals", .value = "card" }} });
    claimed.json = try std.json.parseFromSliceLeaky(std.json.Value, headless.arena(), claimed.body, .{});
    for ((try claimed.field(&.{ "result", "tools" })).array.items, api.tools) |listed, expected| {
        try std.testing.expectEqual(expected.requires_user_interaction, asksForPerson(listed));
    }
}

test "tools/call list_entities returns the stub entities as JSON text" {
    var harness = try Harness.start();
    defer harness.stop();
    const reply = try harness.callTool("list_entities", "{}");
    try std.testing.expectEqual(std.http.Status.ok, reply.status);
    try std.testing.expect((try reply.field(&.{"result"})).object.get("isError") == null);
    try std.testing.expectEqualStrings("text", (try reply.field(&.{ "result", "content", "0", "type" })).string);
    const listed = try harness.resultTextJson(reply);
    try std.testing.expectEqual(3, listed.object.get("total").?.integer);
    const entities = listed.object.get("entities").?.array.items;
    try std.testing.expectEqual(3, entities.len);
    try std.testing.expectEqualStrings("Main Camera", entities[0].object.get("name").?.string);
    try std.testing.expectEqual(1, entities[0].object.get("id").?.integer);
    try std.testing.expectEqualStrings("Camera", entities[0].object.get("components").?.array.items[1].string);
}

test "tools/call spawn creates an entity that get_entity and list_entities then show" {
    var harness = try Harness.start();
    defer harness.stop();
    const spawned = try harness.callTool("spawn", "{\"name\":\"Ball\",\"components\":{\"Transform\":{\"position\":[1,2,3]},\"MeshRenderer\":{\"mesh\":\"sphere\"}}}");
    try std.testing.expectEqual(std.http.Status.ok, spawned.status);
    const spawn_result = try harness.resultTextJson(spawned);
    const entity = spawn_result.object.get("entity").?.integer;
    try std.testing.expectEqual(4, entity);

    const got = try harness.callTool("get_entity", "{\"entity\":4}");
    const detail = try harness.resultTextJson(got);
    try std.testing.expectEqualStrings("Ball", detail.object.get("name").?.string);
    try std.testing.expect(detail.object.get("parent").? == .null);
    const transform = detail.object.get("components").?.object.get("Transform").?.object;
    try std.testing.expectEqual(3, transform.get("position").?.array.items[2].integer);
    try std.testing.expectEqualStrings("sphere", detail.object.get("components").?.object.get("MeshRenderer").?.object.get("mesh").?.string);

    const listed = try harness.callTool("list_entities", "{}");
    try std.testing.expectEqual(4, (try harness.resultTextJson(listed)).object.get("entities").?.array.items.len);

    const set = try harness.callTool("set_component", "{\"entity\":4,\"component\":\"Transform\",\"fields\":{\"scale\":[2,2,2]}}");
    try std.testing.expect(std.mem.find(u8, (try set.field(&.{ "result", "content", "0", "text" })).string, "Transform") != null);

    const renamed = try harness.callTool("rename", "{\"entity\":4,\"name\":\"Marble\"}");
    try std.testing.expectEqual(std.http.Status.ok, renamed.status);
    const after_rename = try harness.resultTextJson(try harness.callTool("get_entity", "{\"entity\":4}"));
    try std.testing.expectEqualStrings("Marble", after_rename.object.get("name").?.string);

    const destroyed = try harness.callTool("destroy", "{\"entity\":4}");
    try std.testing.expectEqual(std.http.Status.ok, destroyed.status);
    try std.testing.expectEqual(3, harness.stub.entityCount());
}

test "tools/call reparent carries the sibling index through to the op" {
    var harness = try Harness.start();
    defer harness.stop();
    const moved = try harness.callTool("reparent", "{\"entity\":2,\"parent\":1,\"index\":0}");
    try std.testing.expect((try moved.field(&.{"result"})).object.get("isError") == null);
    const text = (try moved.field(&.{ "result", "content", "0", "text" })).string;
    try std.testing.expect(std.mem.find(u8, text, "position 0") != null);
    // The op saw the index: the stub writes it into its log line.
    const logs = try harness.callTool("logs", "{}");
    try std.testing.expect(std.mem.find(u8, logs.body, "reparent: 2 under 1 at 0") != null);
    // A negative index is a bad argument, not a clamp.
    const refused = try harness.callTool("reparent", "{\"entity\":2,\"parent\":1,\"index\":-1}");
    try std.testing.expectEqual(@as(i64, -32602), try refused.errorCode());
}

test "tools/call screenshot returns a text block and an image block with the PNG" {
    var harness = try Harness.start();
    defer harness.stop();
    const path = try harness.tmpPath("frame.png");
    const arguments = try std.fmt.allocPrint(harness.arena(), "{{\"path\":\"{s}\",\"width\":320,\"height\":180,\"camera\":\"editor\"}}", .{path});
    const reply = try harness.callTool("screenshot", arguments);
    try std.testing.expectEqual(std.http.Status.ok, reply.status);
    const content = (try reply.field(&.{ "result", "content" })).array.items;
    try std.testing.expectEqual(2, content.len);
    const info = try harness.resultTextJson(reply);
    try std.testing.expectEqualStrings(path, info.object.get("path").?.string);
    try std.testing.expectEqual(320, info.object.get("width").?.integer);
    try std.testing.expectEqualStrings("editor", info.object.get("camera").?.string);
    try std.testing.expectEqualStrings("image", content[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("image/png", content[1].object.get("mimeType").?.string);
    const encoded = content[1].object.get("data").?.string;
    const decoder = std.base64.standard.Decoder;
    const decoded = try harness.arena().alloc(u8, try decoder.calcSizeForSlice(encoded));
    try decoder.decode(decoded, encoded);
    try std.testing.expectEqualStrings("\x89PNG\r\n\x1a\n", decoded[0..8]);
}

test "a screenshot taken while the game is played says which frame it shows, and one of a stopped scene does not" {
    var harness = try Harness.start();
    defer harness.stop();
    const path = try harness.tmpPath("played.png");
    const arguments = try std.fmt.allocPrint(harness.arena(), "{{\"path\":\"{s}\"}}", .{path});
    const stopped = try harness.resultTextJson(try harness.callTool("screenshot", arguments));
    try std.testing.expect(stopped.object.get("frame") == null);
    try harness.stub.ops().setPlayState(.playing);
    const played = try harness.resultTextJson(try harness.callTool("screenshot", arguments));
    const state = try harness.stub.ops().getState(harness.arena(), .{});
    try std.testing.expectEqual(@as(i64, @intCast(state.frame)), played.object.get("frame").?.integer);
}

test "tools/call play_sound reports what it started and refuses an unknown bus" {
    var harness = try Harness.start();
    defer harness.stop();
    const reply = try harness.callTool("play_sound", "{\"clip\":\"assets/coin.wav\",\"volume\":0.5,\"bus\":\"ui\",\"position\":[1,2,3]}");
    try std.testing.expectEqual(std.http.Status.ok, reply.status);
    try std.testing.expect((try reply.field(&.{"result"})).object.get("isError") == null);
    const text = (try reply.field(&.{ "result", "content", "0", "text" })).string;
    try std.testing.expect(std.mem.indexOf(u8, text, "assets/coin.wav") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ui bus") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "at 1 2 3") != null);

    // A typo in the bus is the op refusing, so it is a tool result with
    // isError, not a protocol error: the model reads it and tries again.
    const bad_bus = try harness.callTool("play_sound", "{\"clip\":\"assets/coin.wav\",\"bus\":\"kazoo\"}");
    try std.testing.expect((try bad_bus.field(&.{ "result", "isError" })).bool);
    try std.testing.expect(std.mem.indexOf(u8, (try bad_bus.field(&.{ "result", "content", "0", "text" })).string, "InvalidField") != null);

    // A missing clip is the arguments not fitting the schema: -32602.
    const no_clip = try harness.callTool("play_sound", "{}");
    try std.testing.expectEqual(@as(i64, -32602), try no_clip.errorCode());
    const bad_position = try harness.callTool("play_sound", "{\"clip\":\"assets/coin.wav\",\"position\":[1,2]}");
    try std.testing.expectEqual(@as(i64, -32602), try bad_position.errorCode());
}

test "tools/call play_cue says what it started, and refuses what is not a place or a seed" {
    var harness = try Harness.start();
    defer harness.stop();
    const reply = try harness.callTool("play_cue", "{\"name\":\"hit\",\"at\":[1,2,3],\"normal\":[0,1,0],\"seed\":7,\"scale\":2}");
    try std.testing.expect((try reply.field(&.{"result"})).object.get("isError") == null);
    try std.testing.expect(std.mem.startsWith(u8, (try reply.field(&.{ "result", "content", "0", "text" })).string, "hit:"));
    const nameless = try harness.callTool("play_cue", "{}");
    try std.testing.expectEqual(@as(i64, -32602), try nameless.errorCode());
    const flat = try harness.callTool("play_cue", "{\"name\":\"hit\",\"at\":[1,2]}");
    try std.testing.expectEqual(@as(i64, -32602), try flat.errorCode());
    const long_seed = try harness.callTool("play_cue", "{\"name\":\"hit\",\"seed\":5000000000}");
    try std.testing.expectEqual(@as(i64, -32602), try long_seed.errorCode());
}

test "resources/list matches api.resources and resources/read serves each one" {
    var harness = try Harness.start();
    defer harness.stop();
    const listed = try harness.rpc("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"resources/list\"}");
    const entries = (try listed.field(&.{ "result", "resources" })).array.items;
    try std.testing.expectEqual(api.resources.len, entries.len);
    for (api.resources, entries) |expected, actual| {
        try std.testing.expectEqualStrings(expected.uri, actual.object.get("uri").?.string);
        try std.testing.expectEqualStrings(expected.name, actual.object.get("name").?.string);
        try std.testing.expectEqualStrings(expected.mime_type, actual.object.get("mimeType").?.string);
    }

    for (api.resources) |resource| {
        const body = try std.fmt.allocPrint(harness.arena(), "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"resources/read\",\"params\":{{\"uri\":\"{s}\"}}}}", .{resource.uri});
        const reply = try harness.rpc(body);
        try std.testing.expectEqual(std.http.Status.ok, reply.status);
        const contents = (try reply.field(&.{ "result", "contents" })).array.items;
        try std.testing.expectEqual(1, contents.len);
        try std.testing.expectEqualStrings(resource.uri, contents[0].object.get("uri").?.string);
        try std.testing.expectEqualStrings(resource.mime_type, contents[0].object.get("mimeType").?.string);
        const text = contents[0].object.get("text").?.string;
        if (std.mem.eql(u8, resource.uri, "zigame://scene")) {
            const scene = try std.json.parseFromSliceLeaky(std.json.Value, harness.arena(), text, .{});
            try std.testing.expectEqual(3, scene.object.get("entities").?.array.items.len);
        } else if (std.mem.eql(u8, resource.uri, "zigame://schema")) {
            const schema = try std.json.parseFromSliceLeaky(std.json.Value, harness.arena(), text, .{});
            try std.testing.expect(schema.object.get("$defs") != null);
        } else if (std.mem.eql(u8, resource.uri, "zigame://events")) {
            // The event trace: the same JSON array the `events` tool returns.
            const events = try std.json.parseFromSliceLeaky(std.json.Value, harness.arena(), text, .{});
            try std.testing.expect(events == .array);
        } else if (std.mem.eql(u8, resource.uri, "zigame://history")) {
            // The stub has no project repository, so there is no history — and
            // that must still READ, with the shape intact and a reason, rather
            // than turning `resources/read` into an error reply (docs/HISTORY.md
            // → "How it is wired"). The `history` tool keeps the refusal.
            const log = try std.json.parseFromSliceLeaky(std.json.Value, harness.arena(), text, .{});
            try std.testing.expectEqual(0, log.object.get("checkpoints").?.array.items.len);
            try std.testing.expect(log.object.get("head") != null);
            try std.testing.expect(log.object.get("branch") != null);
            try std.testing.expect(log.object.get("reason").?.string.len > 0);
            const refused = try harness.callTool("history", "{}");
            try std.testing.expect((try refused.field(&.{ "result", "isError" })).bool);
        } else if (std.mem.eql(u8, resource.uri, "zigame://selection")) {
            // Nothing is selected until something selects it, and that reads as
            // an empty set rather than as nothing at all.
            const empty = try std.json.parseFromSliceLeaky(std.json.Value, harness.arena(), text, .{});
            try std.testing.expect(empty.object.get("primary").? == .null);
            try std.testing.expectEqual(0, empty.object.get("entities").?.array.items.len);

            // And it follows the `select` tool, with the names, so an agent can
            // answer "make THIS one red" from one read.
            const selected = try harness.callTool("select", "{\"entities\":[1,3],\"primary\":3}");
            try std.testing.expect((try selected.field(&.{"result"})).object.get("isError") == null);
            const again = try harness.rpc(body);
            const written = (try again.field(&.{ "result", "contents" })).array.items[0].object.get("text").?.string;
            const selection = try std.json.parseFromSliceLeaky(std.json.Value, harness.arena(), written, .{});
            try std.testing.expectEqual(3, selection.object.get("primary").?.integer);
            const items = selection.object.get("entities").?.array.items;
            try std.testing.expectEqual(2, items.len);
            try std.testing.expectEqualStrings("Main Camera", items[0].object.get("name").?.string);
            try std.testing.expectEqualStrings("Crate", items[1].object.get("name").?.string);
        } else {
            try std.testing.expect(std.mem.find(u8, text, "[info] stub:") != null);
        }
    }
    const templates = try harness.rpc("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"resources/templates/list\"}");
    try std.testing.expectEqual(0, (try templates.field(&.{ "result", "resourceTemplates" })).array.items.len);
}

test "a body that is not JSON is a -32700 parse error with HTTP 400" {
    var harness = try Harness.start();
    defer harness.stop();
    const reply = try harness.rpc("{\"jsonrpc\": oops");
    try std.testing.expectEqual(std.http.Status.bad_request, reply.status);
    try std.testing.expectEqual(-32700, try reply.errorCode());
    try std.testing.expect((try reply.field(&.{"id"})) == .null);
}

test "a message that is not a JSON-RPC 2.0 request is a -32600 invalid request" {
    var harness = try Harness.start();
    defer harness.stop();
    const reply = try harness.rpc("{\"jsonrpc\":\"1.0\",\"id\":11,\"method\":\"ping\"}");
    try std.testing.expectEqual(std.http.Status.bad_request, reply.status);
    try std.testing.expectEqual(-32600, try reply.errorCode());
    try std.testing.expectEqual(11, (try reply.field(&.{"id"})).integer);
    const no_method = try harness.rpc("{\"jsonrpc\":\"2.0\",\"id\":12}");
    try std.testing.expectEqual(-32600, try no_method.errorCode());
}

test "an unknown method is -32601 with the id echoed" {
    var harness = try Harness.start();
    defer harness.stop();
    const reply = try harness.rpc("{\"jsonrpc\":\"2.0\",\"id\":\"abc\",\"method\":\"prompts/list\"}");
    try std.testing.expectEqual(std.http.Status.ok, reply.status);
    try std.testing.expectEqual(-32601, try reply.errorCode());
    try std.testing.expectEqualStrings("abc", (try reply.field(&.{"id"})).string);
}

test "tools/call with an unknown tool or bad arguments is -32602" {
    var harness = try Harness.start();
    defer harness.stop();
    const unknown = try harness.callTool("teleport", "{}");
    try std.testing.expectEqual(-32602, try unknown.errorCode());
    try std.testing.expect(std.mem.find(u8, (try unknown.field(&.{ "error", "message" })).string, "teleport") != null);

    const missing = try harness.callTool("get_entity", "{}");
    try std.testing.expectEqual(-32602, try missing.errorCode());
    try std.testing.expect(std.mem.find(u8, (try missing.field(&.{ "error", "message" })).string, "entity") != null);

    const wrong_type = try harness.callTool("get_entity", "{\"entity\":\"one\"}");
    try std.testing.expectEqual(-32602, try wrong_type.errorCode());
    // `camera` is a string: `game`, `editor` or a saved view's name or slot.
    const bad_camera = try harness.callTool("screenshot", "{\"camera\":7}");
    try std.testing.expectEqual(-32602, try bad_camera.errorCode());

    const no_name = try harness.rpc("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"arguments\":{}}}");
    try std.testing.expectEqual(-32602, try no_name.errorCode());
    const no_params = try harness.rpc("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\"}");
    try std.testing.expectEqual(-32602, try no_params.errorCode());
}

test "an op failure is a tool result with isError, not a protocol error" {
    var harness = try Harness.start();
    defer harness.stop();
    const reply = try harness.callTool("get_entity", "{\"entity\":999}");
    try std.testing.expectEqual(std.http.Status.ok, reply.status);
    try std.testing.expect(reply.json.object.get("error") == null);
    try std.testing.expect((try reply.field(&.{ "result", "isError" })).bool);
    try std.testing.expect(std.mem.startsWith(u8, (try reply.field(&.{ "result", "content", "0", "text" })).string, "NotFound"));

    const bad_component = try harness.callTool("spawn", "{\"name\":\"x\",\"components\":{\"Nope\":{}}}");
    try std.testing.expect((try bad_component.field(&.{ "result", "isError" })).bool);
    try std.testing.expect(std.mem.startsWith(u8, (try bad_component.field(&.{ "result", "content", "0", "text" })).string, "InvalidComponent"));
}

test "resources/read of an unknown uri is -32002 with the uri in data" {
    var harness = try Harness.start();
    defer harness.stop();
    const reply = try harness.rpc("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"resources/read\",\"params\":{\"uri\":\"zigame://nope\"}}");
    try std.testing.expectEqual(std.http.Status.ok, reply.status);
    try std.testing.expectEqual(-32002, try reply.errorCode());
    try std.testing.expectEqualStrings("zigame://nope", (try reply.field(&.{ "error", "data", "uri" })).string);
    const no_uri = try harness.rpc("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"resources/read\",\"params\":{}}");
    try std.testing.expectEqual(-32602, try no_uri.errorCode());
}

test "a batch is answered with an array of responses, notifications excluded" {
    var harness = try Harness.start();
    defer harness.stop();
    const reply = try harness.rpc("[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"},{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"},{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"nope\"},5]");
    try std.testing.expectEqual(std.http.Status.ok, reply.status);
    const responses = reply.json.array.items;
    try std.testing.expectEqual(3, responses.len);
    try std.testing.expectEqual(1, responses[0].object.get("id").?.integer);
    try std.testing.expectEqual(-32601, responses[1].object.get("error").?.object.get("code").?.integer);
    try std.testing.expectEqual(-32600, responses[2].object.get("error").?.object.get("code").?.integer);
    const only_notifications = try harness.send("[{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}]", .{});
    try std.testing.expectEqual(std.http.Status.accepted, only_notifications.status);
}

test "the transport rejects GET, other paths, non-JSON content, non-JSON accept and foreign origins" {
    var harness = try Harness.start();
    defer harness.stop();
    const get = try harness.send(null, .{ .method = .GET, .content_type = null });
    try std.testing.expectEqual(std.http.Status.method_not_allowed, get.status);
    const delete = try harness.send(null, .{ .method = .DELETE, .content_type = null });
    try std.testing.expectEqual(std.http.Status.method_not_allowed, delete.status);
    const elsewhere = try harness.send("{}", .{ .path = "/other" });
    try std.testing.expectEqual(std.http.Status.not_found, elsewhere.status);
    const with_query = try harness.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}", .{ .path = "/mcp/?x=1" });
    try std.testing.expectEqual(std.http.Status.ok, with_query.status);
    const form = try harness.send("{}", .{ .content_type = "application/x-www-form-urlencoded" });
    try std.testing.expectEqual(std.http.Status.unsupported_media_type, form.status);
    const charset = try harness.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}", .{ .content_type = "application/json; charset=utf-8" });
    try std.testing.expectEqual(std.http.Status.ok, charset.status);
    const sse_only = try harness.send("{}", .{ .accept = "text/event-stream" });
    try std.testing.expectEqual(std.http.Status.not_acceptable, sse_only.status);
    const any = try harness.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}", .{ .accept = "*/*" });
    try std.testing.expectEqual(std.http.Status.ok, any.status);
    const foreign = try harness.send("{}", .{ .extra_headers = &.{.{ .name = "origin", .value = "https://evil.example" }} });
    try std.testing.expectEqual(std.http.Status.forbidden, foreign.status);
    const local = try harness.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}", .{ .extra_headers = &.{.{ .name = "origin", .value = "http://localhost:3000" }} });
    try std.testing.expectEqual(std.http.Status.ok, local.status);
}

test "port reports the bound ephemeral port, url names it, and stop joins the listener" {
    const stub = try StubOps.create(std.testing.allocator, std.testing.io);
    defer stub.destroy();
    const server = try Server.start(std.testing.allocator, .{ .port = 0, .io = std.testing.io }, stub.ops());
    try std.testing.expect(server.port() != 0);
    const url = try server.url(std.testing.allocator);
    defer std.testing.allocator.free(url);
    const expected = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/mcp", .{server.port()});
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, url);
    server.stop();
}

test "header helpers classify origins, accept and content types" {
    try std.testing.expect(server_mod.isLocalOrigin("http://localhost:5173"));
    try std.testing.expect(server_mod.isLocalOrigin("http://127.0.0.1"));
    try std.testing.expect(server_mod.isLocalOrigin("http://[::1]:8080/path"));
    try std.testing.expect(!server_mod.isLocalOrigin("https://example.com"));
    try std.testing.expect(!server_mod.isLocalOrigin("null"));
    try std.testing.expect(server_mod.acceptsJson("application/json, text/event-stream"));
    try std.testing.expect(server_mod.acceptsJson("text/event-stream;q=0.9, */*;q=0.1"));
    try std.testing.expect(!server_mod.acceptsJson("text/event-stream"));
    try std.testing.expect(server_mod.isJsonContentType("Application/JSON; charset=utf-8"));
    try std.testing.expect(!server_mod.isJsonContentType("text/plain"));
    try std.testing.expect(server_mod.pathMatches("/mcp?session=1", "/mcp"));
    try std.testing.expect(server_mod.pathMatches("/mcp/", "/mcp"));
    try std.testing.expect(!server_mod.pathMatches("/mcpx", "/mcp"));
}

/// A stand-in for the editor's approve bridge: records the last call and
/// answers with an allow that echoes what it was given.
const FakeApprover = struct {
    tool_name: ?[]u8 = null,
    input_json: ?[]u8 = null,
    tool_use_id: ?[]u8 = null,
    suggestions_json: ?[]u8 = null,
    calls: u32 = 0,

    fn handler(self: *FakeApprover) server_mod.ApproveHandler {
        return .{ .ctx = self, .call = call };
    }

    fn call(ctx: *anyopaque, allocator: std.mem.Allocator, request: @import("tools.zig").ApprovalRequest) error{OutOfMemory}![]u8 {
        const self: *FakeApprover = @ptrCast(@alignCast(ctx));
        self.deinit();
        self.tool_name = try std.testing.allocator.dupe(u8, request.tool_name);
        self.input_json = try std.testing.allocator.dupe(u8, request.input_json);
        self.tool_use_id = try std.testing.allocator.dupe(u8, request.tool_use_id);
        self.suggestions_json = try std.testing.allocator.dupe(u8, request.suggestions_json);
        self.calls += 1;
        return std.fmt.allocPrint(allocator, "{{\"behavior\":\"allow\",\"updatedInput\":{s},\"updatedPermissions\":{s}}}", .{ request.input_json, request.suggestions_json });
    }

    fn deinit(self: *FakeApprover) void {
        if (self.tool_name) |text| std.testing.allocator.free(text);
        if (self.input_json) |text| std.testing.allocator.free(text);
        if (self.tool_use_id) |text| std.testing.allocator.free(text);
        if (self.suggestions_json) |text| std.testing.allocator.free(text);
        self.tool_name = null;
        self.input_json = null;
        self.tool_use_id = null;
        self.suggestions_json = null;
    }
};

test "tools/call approve without a handler denies with 'no interactive host'" {
    var harness = try Harness.start();
    defer harness.stop();
    const reply = try harness.callTool("approve", "{\"tool_name\":\"Bash\",\"input\":{\"command\":\"rm -rf /\"},\"tool_use_id\":\"toolu_1\"}");
    try std.testing.expectEqual(std.http.Status.ok, reply.status);
    try std.testing.expect((try reply.field(&.{"result"})).object.get("isError") == null);
    const content = (try reply.field(&.{ "result", "content" })).array.items;
    try std.testing.expectEqual(1, content.len);
    try std.testing.expectEqualStrings("text", content[0].object.get("type").?.string);
    const decision = try harness.resultTextJson(reply);
    try std.testing.expectEqualStrings("deny", decision.object.get("behavior").?.string);
    try std.testing.expectEqualStrings("no interactive host", decision.object.get("message").?.string);
}

test "tools/call approve hands the CLI's prompt to the handler and returns its JSON as one text block" {
    var approver: FakeApprover = .{};
    defer approver.deinit();
    var harness = try Harness.startWith(approver.handler());
    defer harness.stop();

    // The captured shape, plus a suggestions array.
    const reply = try harness.callTool("approve", "{\"tool_name\":\"Write\",\"input\":{\"file_path\":\"D:\\\\proj\\\\hello.txt\",\"content\":\"hi\"},\"tool_use_id\":\"toolu_01Hn\",\"permission_suggestions\":[{\"type\":\"addRules\",\"rules\":[{\"toolName\":\"Write\"}]}]}");
    try std.testing.expectEqual(std.http.Status.ok, reply.status);
    try std.testing.expectEqual(1, approver.calls);
    try std.testing.expectEqualStrings("Write", approver.tool_name.?);
    try std.testing.expectEqualStrings("toolu_01Hn", approver.tool_use_id.?);
    const input = try std.json.parseFromSliceLeaky(std.json.Value, harness.arena(), approver.input_json.?, .{});
    try std.testing.expectEqualStrings("hi", input.object.get("content").?.string);
    const suggestions = try std.json.parseFromSliceLeaky(std.json.Value, harness.arena(), approver.suggestions_json.?, .{});
    try std.testing.expectEqualStrings("addRules", suggestions.array.items[0].object.get("type").?.string);

    const content = (try reply.field(&.{ "result", "content" })).array.items;
    try std.testing.expectEqual(1, content.len);
    const decision = try harness.resultTextJson(reply);
    try std.testing.expectEqualStrings("allow", decision.object.get("behavior").?.string);
    try std.testing.expectEqualStrings("hi", decision.object.get("updatedInput").?.object.get("content").?.string);
    try std.testing.expectEqual(1, decision.object.get("updatedPermissions").?.array.items.len);

    // AskUserQuestion travels the same road; missing optional fields default.
    const question = try harness.callTool("approve", "{\"tool_name\":\"AskUserQuestion\",\"input\":{\"questions\":[]}}");
    try std.testing.expectEqual(2, approver.calls);
    try std.testing.expectEqualStrings("AskUserQuestion", approver.tool_name.?);
    try std.testing.expectEqualStrings("", approver.tool_use_id.?);
    try std.testing.expectEqualStrings("[]", approver.suggestions_json.?);
    try std.testing.expectEqualStrings("allow", (try harness.resultTextJson(question)).object.get("behavior").?.string);

    // A non-object input is a schema violation, not a prompt.
    const bad = try harness.callTool("approve", "{\"tool_name\":\"Bash\",\"input\":\"ls\"}");
    try std.testing.expectEqual(-32602, try bad.errorCode());
    try std.testing.expectEqual(2, approver.calls);
}

test "a Codex PermissionRequest hook call gets an explicit allow or deny in Codex's hook shape" {
    // Codex reads any reply without its `hookSpecificOutput.decision` as "no
    // decision" and hands the approval to its own model reviewer (captured on
    // codex-cli 0.155), so the bridge's answer is rewrapped for a hook call —
    // the handler's allow, and a deny with no handler at all.
    const hook_call = "{\"tool_name\":\"Bash\",\"input\":{\"command\":\"mkdir made-by-codex\",\"description\":\"Make a folder outside the sandbox?\"},\"tool_use_id\":\"01a0dd9c-a859\",\"hook_event_name\":\"PermissionRequest\"}";
    {
        var approver: FakeApprover = .{};
        defer approver.deinit();
        var harness = try Harness.startWith(approver.handler());
        defer harness.stop();
        const reply = try harness.callTool("approve", hook_call);
        try std.testing.expectEqualStrings("Bash", approver.tool_name.?);
        try std.testing.expectEqualStrings("mkdir made-by-codex", (try std.json.parseFromSliceLeaky(std.json.Value, harness.arena(), approver.input_json.?, .{})).object.get("command").?.string);
        const output = (try harness.resultTextJson(reply)).object.get("hookSpecificOutput").?.object;
        try std.testing.expectEqualStrings("PermissionRequest", output.get("hookEventName").?.string);
        const decision = output.get("decision").?.object;
        try std.testing.expectEqualStrings("allow", decision.get("behavior").?.string);
        // Codex refuses these two in a PermissionRequest decision.
        try std.testing.expect(decision.get("updatedInput") == null);
        try std.testing.expect(decision.get("updatedPermissions") == null);
    }
    {
        var harness = try Harness.start();
        defer harness.stop();
        const reply = try harness.callTool("approve", hook_call);
        const decision = (try harness.resultTextJson(reply)).object.get("hookSpecificOutput").?.object.get("decision").?.object;
        try std.testing.expectEqualStrings("deny", decision.get("behavior").?.string);
        try std.testing.expectEqualStrings("no interactive host", decision.get("message").?.string);
    }
}

test "a Codex hook call with arguments the bridge cannot read still gets a decision in Codex's shape" {
    // A JSON-RPC error is "no decision" to Codex, which then asks its own model
    // reviewer instead of the person: a freeform tool's text
    // input reaches the person, and anything unreadable is an explicit deny.
    var approver: FakeApprover = .{};
    defer approver.deinit();
    var harness = try Harness.startWith(approver.handler());
    defer harness.stop();

    const freeform = try harness.callTool("approve", "{\"tool_name\":\"apply_patch\",\"input\":\"*** Begin Patch\",\"hook_event_name\":\"PermissionRequest\"}");
    try std.testing.expectEqual(std.http.Status.ok, freeform.status);
    try std.testing.expectEqual(1, approver.calls);
    try std.testing.expectEqualStrings("\"*** Begin Patch\"", approver.input_json.?);
    const allowed = (try harness.resultTextJson(freeform)).object.get("hookSpecificOutput").?.object.get("decision").?.object;
    try std.testing.expectEqualStrings("allow", allowed.get("behavior").?.string);

    const unreadable = try harness.callTool("approve", "{\"tool_name\":\"Bash\",\"input\":{},\"tool_use_id\":5,\"hook_event_name\":\"PermissionRequest\"}");
    try std.testing.expectEqual(1, approver.calls);
    const denied = (try harness.resultTextJson(unreadable)).object.get("hookSpecificOutput").?.object.get("decision").?.object;
    try std.testing.expectEqualStrings("deny", denied.get("behavior").?.string);
}

test "step and replay refuse frame counts that would hold the editor's frame loop for hours" {
    // Both run on the owner thread through the mailbox, and both are
    // auto-approved: `step 4294967295` froze the editor, Esc included.
    // The cap is one call's worth; call again to go on.
    var harness = try Harness.start();
    defer harness.stop();
    const step = try harness.callTool("step", "{\"frames\":4294967295}");
    try std.testing.expectEqual(-32602, try step.errorCode());
    const replay = try harness.callTool("replay", "{\"path\":\"replays/a.replay\",\"until\":9007199254740991}");
    try std.testing.expectEqual(-32602, try replay.errorCode());
    const fine = try harness.callTool("step", "{\"frames\":36000}");
    try std.testing.expect(fine.json.object.get("error") == null);
}

test "a body nested deeper than any walker handles is a parse error, and the server keeps answering" {
    // std.json parses any depth, but re-serializing the Value (every object
    // argument is) panics at level 257 under safety checks and overflows the
    // stack without them.
    var harness = try Harness.start();
    defer harness.stop();
    const depth = 300;
    var arguments: std.ArrayList(u8) = .empty;
    try arguments.appendSlice(harness.arena(), "{\"settings\":{\"junk\":");
    try arguments.appendNTimes(harness.arena(), '[', depth);
    try arguments.appendNTimes(harness.arena(), ']', depth);
    try arguments.appendSlice(harness.arena(), "}}");
    const reply = try harness.callTool("set_perf_settings", arguments.items);
    try std.testing.expectEqual(std.http.Status.bad_request, reply.status);
    try std.testing.expectEqual(-32700, try reply.errorCode());
    const ping = try harness.rpc("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}");
    try std.testing.expectEqual(std.http.Status.ok, ping.status);
}

test "tools/call rumble answers numbers and the trace row, refuses a pad out of range, and set_input_map flips the switch alone" {
    var harness = try Harness.start();
    defer harness.stop();
    const reply = try harness.callTool("rumble", "{\"low\":0.8,\"high\":0.2,\"seconds\":0.3}");
    try std.testing.expectEqual(std.http.Status.ok, reply.status);
    try std.testing.expect((try reply.field(&.{"result"})).object.get("isError") == null);
    const text = (try reply.field(&.{ "result", "content", "0", "text" })).string;
    const answer = try std.json.parseFromSliceLeaky(std.json.Value, harness.arena(), text, .{});
    // The stub is a host with no controllers: it reaches nothing, says so,
    // and the request is in the trace anyway.
    try std.testing.expectEqual(@as(i64, 0), answer.object.get("connected").?.integer);
    try std.testing.expectEqual(@as(i64, 0), answer.object.get("delivered").?.integer);
    try std.testing.expect(std.mem.indexOf(u8, answer.object.get("note").?.string, "no controller") != null);
    const traced = try harness.callTool("events", "{\"kind\":\"rumble\"}");
    const trace_text = (try traced.field(&.{ "result", "content", "0", "text" })).string;
    try std.testing.expect(std.mem.indexOf(u8, trace_text, "0.8") != null);

    // Out of range is the op refusing (isError); a pad of 0 is the arguments
    // not fitting (-32602), because pads are counted from 1.
    const loud = try harness.callTool("rumble", "{\"low\":2}");
    try std.testing.expect((try loud.field(&.{ "result", "isError" })).bool);
    const zeroth = try harness.callTool("rumble", "{\"pad\":0}");
    try std.testing.expectEqual(@as(i64, -32602), try zeroth.errorCode());

    // The switch alone is a whole set_input_map; anything else still needs
    // an action.
    const off = try harness.callTool("set_input_map", "{\"haptics\":false}");
    try std.testing.expect((try off.field(&.{"result"})).object.get("isError") == null);
    try std.testing.expect(std.mem.indexOf(u8, (try off.field(&.{ "result", "content", "0", "text" })).string, "off") != null);
    const nameless = try harness.callTool("set_input_map", "{\"keys\":[\"J\"]}");
    try std.testing.expectEqual(@as(i64, -32602), try nameless.errorCode());
}

test "tools/call controllers answers whose each is and moves one; set_input_map takes local_players alone" {
    var harness = try Harness.start();
    defer harness.stop();
    const listed = try harness.callTool("controllers", "{}");
    const text = (try listed.field(&.{ "result", "content", "0", "text" })).string;
    const answer = try std.json.parseFromSliceLeaky(api.ControllersResult, harness.arena(), text, .{});
    try std.testing.expectEqual(@as(u8, 2), answer.local_players);
    try std.testing.expectEqualStrings("Test Pad B", answer.controllers[1].name);
    try std.testing.expectEqual(@as(u8, 2), answer.controllers[1].player);

    const moved = try harness.callTool("controllers", "{\"controller\":2,\"player\":1}");
    const after = try std.json.parseFromSliceLeaky(api.ControllersResult, harness.arena(), (try moved.field(&.{ "result", "content", "0", "text" })).string, .{});
    try std.testing.expectEqual(@as(u8, 1), after.controllers[1].player);
    // Half a move is the arguments not fitting; one there cannot be, the op refusing.
    try std.testing.expectEqual(@as(i64, -32602), try (try harness.callTool("controllers", "{\"controller\":2}")).errorCode());
    try std.testing.expect((try (try harness.callTool("controllers", "{\"controller\":5,\"player\":1}")).field(&.{ "result", "isError" })).bool);

    const two = try harness.callTool("set_input_map", "{\"local_players\":2}");
    try std.testing.expect(std.mem.indexOf(u8, (try two.field(&.{ "result", "content", "0", "text" })).string, "2 people play") != null);
    try std.testing.expectEqual(@as(i64, -32602), try (try harness.callTool("set_input_map", "{\"local_players\":9}")).errorCode());
    _ = try harness.callTool("rumble", "{\"player\":2}");
    const traced = try harness.callTool("events", "{\"kind\":\"rumble\"}");
    try std.testing.expect(std.mem.indexOf(u8, (try traced.field(&.{ "result", "content", "0", "text" })).string, "player") != null);
}

test "time controls cross MCP: a speed and the switch in get_state, a refusal, play from a view, restart without history" {
    var harness = try Harness.start();
    defer harness.stop();
    const set = try harness.callTool("set_time_controls", "{\"scale\":0.25,\"pause_on_error\":true}");
    try std.testing.expect((try set.field(&.{"result"})).object.get("isError") == null);
    try std.testing.expect(std.mem.indexOf(u8, (try set.field(&.{ "result", "content", "0", "text" })).string, "0.25x") != null);
    const state = try harness.resultTextJson(try harness.callTool("get_state", "{}"));
    try std.testing.expectEqual(@as(f64, 0.25), state.object.get("time_scale").?.float);
    try std.testing.expect(state.object.get("pause_on_error").?.bool);
    // Out of range is the op refusing, and the speed stays.
    const fast = try harness.callTool("set_time_controls", "{\"scale\":50}");
    try std.testing.expect((try fast.field(&.{ "result", "isError" })).bool);
    const after = try harness.resultTextJson(try harness.callTool("get_state", "{}"));
    try std.testing.expectEqual(@as(f64, 0.25), after.object.get("time_scale").?.float);

    // A host with no editor camera needs a view; half a view is a bad call.
    const bare = try harness.callTool("play_from_here", "{}");
    try std.testing.expect((try bare.field(&.{ "result", "isError" })).bool);
    const half = try harness.callTool("play_from_here", "{\"position\":[0,5,5]}");
    try std.testing.expectEqual(@as(i64, -32602), try half.errorCode());
    const viewed = try harness.callTool("play_from_here", "{\"position\":[0,5,5],\"look_at\":[0,0,0]}");
    try std.testing.expect((try viewed.field(&.{"result"})).object.get("isError") == null);
    try std.testing.expectEqual(api.PlayState.playing, harness.stub.ops().getPlayState());

    // The stub has no git history: an isError result, never a protocol error.
    const restart = try harness.callTool("restart_from_checkpoint", "{}");
    try std.testing.expect((try restart.field(&.{ "result", "isError" })).bool);
}
