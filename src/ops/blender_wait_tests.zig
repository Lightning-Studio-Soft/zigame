//! **Which call waits for which Blender job** (`blender_wait.zig`), as a table:
//! what a call names, how far it reads, and what an open world uses.
const std = @import("std");
const api = @import("api.zig");
const mailbox_mod = @import("mailbox.zig");
const blender_wait = @import("blender_wait.zig");
const Machine = @import("blender_background_tests.zig").Machine;

const Call = mailbox_mod.Mailbox.Call;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "blender_wait: a call names a file by its file name, whatever the folder's spelling, and no other file" {
    const cap = "assets/models/cap.glb";
    const render: Call = .{ .render_asset = .{ .allocator = allocator, .request = .{ .file = "assets\\models\\cap.glb#Peak" } } };
    try expect(blender_wait.names(&render, cap));
    try expect(!blender_wait.names(&render, "assets/models/icecap.glb"));
    try expect(!blender_wait.names(&render, "art/cap.blend"));
    try expect(!blender_wait.names(&render, ""));
    // A component's JSON, and a line of Lua: also the bare word there.
    const spawn: Call = .{ .spawn = .{ .request = .{ .name = "Cap", .components_json = "{\"MeshRenderer\":{\"mesh\":\"assets/models/cap.glb\"}}" } } };
    try expect(blender_wait.names(&spawn, cap));
    const by_word: Call = .{ .run_lua = .{ .allocator = allocator, .request = .{ .source = "for _, name in ipairs{'cap', 'rock'} do put('assets/models/' .. name .. '.glb') end" } } };
    try expect(blender_wait.names(&by_word, cap));
    try expect(blender_wait.names(&by_word, "assets/models/rock.glb"));
    try expect(!blender_wait.names(&by_word, "assets/models/caprock.glb"));
    const other: Call = .{ .run_lua = .{ .allocator = allocator, .request = .{ .source = "print(capital)" } } };
    try expect(!blender_wait.names(&other, cap));
}

test "blender_wait: what a call reads beyond what it names" {
    const status: Call = .{ .blender_status = .{ .allocator = allocator, .request = .{} } };
    try expectEqual(blender_wait.Reach.nothing, blender_wait.reach(&status));
    const waits: Call = .{ .blender_status = .{ .allocator = allocator, .request = .{ .wait = true } } };
    try expectEqual(blender_wait.Reach.project, blender_wait.reach(&waits));
    const stop: Call = .{ .set_play_state = .{ .state = .stopped } };
    try expectEqual(blender_wait.Reach.nothing, blender_wait.reach(&stop));
    const play: Call = .{ .set_play_state = .{ .state = .playing } };
    try expectEqual(blender_wait.Reach.world, blender_wait.reach(&play));
    const list: Call = .{ .list_entities = .{ .allocator = allocator } };
    try expectEqual(blender_wait.Reach.named, blender_wait.reach(&list));
    const checkpoint: Call = .{ .checkpoint = .{ .allocator = allocator, .request = .{ .summary = "a cap" } } };
    try expectEqual(blender_wait.Reach.project, blender_wait.reach(&checkpoint));
    const begins: Call = .{ .start_history = .{ .allocator = allocator } };
    try expectEqual(blender_wait.Reach.project, blender_wait.reach(&begins));
}

test "blender_wait: what only says which model an entity wears waits for none" {
    const spawn: Call = .{ .spawn = .{ .request = .{ .name = "Cap", .components_json = "{\"MeshRenderer\":{\"mesh\":\"assets/models/cap.glb\"}}" } } };
    try expect(blender_wait.onlyWears(&spawn));
    const row = "[{\"name\":\"Cap\",\"position\":[1,0,2],\"components\":{\"MeshRenderer\":{\"mesh\":\"assets/models/cap.glb\"}}}]";
    const place: Call = .{ .place = .{ .allocator = allocator, .request = .{ .entities_json = row } } };
    try expect(blender_wait.onlyWears(&place));
    try expectEqual(blender_wait.Reach.named, blender_wait.reach(&place));
    // On the ground: as high as the model says.
    const stands: Call = .{ .place = .{ .allocator = allocator, .request = .{ .entities_json = "[{\"name\":\"Cap\",\"position\":[1,0,2],\"standing\":true}]" } } };
    try expect(!blender_wait.onlyWears(&stands));
    try expectEqual(blender_wait.Reach.world, blender_wait.reach(&stands));
    const chunk: Call = .{ .run_lua = .{ .allocator = allocator, .request = .{ .source = "zigame.world.find('Cap'):set('MeshRenderer', { mesh = 'assets/models/cap.glb' })" } } };
    try expect(blender_wait.onlyWears(&chunk));
    const plays: Call = .{ .run_lua = .{ .allocator = allocator, .request = .{ .source = "zigame.animation.play(zigame.world.find('fox'), 'run')" } } };
    try expect(!blender_wait.onlyWears(&plays));
    const picture: Call = .{ .render_asset = .{ .allocator = allocator, .request = .{ .file = "assets/models/cap.glb" } } };
    try expect(!blender_wait.onlyWears(&picture));
}

test "blender_wait: the open world uses the model one of its entities draws" {
    var machine = try Machine.init("uses");
    defer machine.deinit();
    const session = machine.session;
    try expect(!blender_wait.worldUses(session, "assets/models/cap.glb"));
    _ = try session.ops().spawn(.{ .name = "Cap", .components_json = "{\"MeshRenderer\":{\"mesh\":\"assets/models/cap.glb\"}}" });
    try expect(blender_wait.worldUses(session, "assets/models/cap.glb"));
    try expect(!blender_wait.worldUses(session, "assets/models/rock.glb"));
    // One node of a model is that model.
    _ = try session.ops().spawn(.{ .name = "Face", .components_json = "{\"MeshRenderer\":{\"mesh\":\"assets/models/rock.glb#Face\"}}" });
    try expect(blender_wait.worldUses(session, "assets/models/rock.glb"));
    try expect(!blender_wait.worldUses(session, ""));
}
