//! `player_settings` on a real session: an agent looks at a player's controls
//! and options in a few lines, changes one, is told whose a key is, and reads
//! that a run of its own leaves the person's file alone.
const std = @import("std");
const tools = @import("tools.zig");
const answer_budget = @import("answer_budget.zig");
const ops_mod = @import("../ops/ops.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Caller = struct {
    ctx: tools.Context,
    problem: []const u8 = "",

    fn text(self: *Caller, arguments_json: []const u8) ![]const u8 {
        const arena = self.ctx.arena;
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        try tools.call(self.ctx, "player_settings", arguments.object, &out, &self.problem);
        const reply = try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
        return reply.object.get("content").?.array.items[0].object.get("text").?.string;
    }

    fn call(self: *Caller, arguments_json: []const u8) !std.json.ObjectMap {
        const answer = try self.text(arguments_json);
        return (std.json.parseFromSliceLeaky(std.json.Value, self.ctx.arena, answer, .{}) catch |err| {
            std.debug.print("not an answer: {s}\n", .{answer});
            return err;
        }).object;
    }
};

fn has(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) != null) return;
    std.debug.print("no {s} in: {s}\n", .{ part, text });
    return error.NotSaid;
}

fn hasNot(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) == null) return;
    std.debug.print("{s} is in: {s}\n", .{ part, text });
    return error.Said;
}

test "an agent looks in a few lines, changes a control and an option, and is told whose a key is" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Buttons", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var agent: Caller = .{ .ctx = .{ .arena = arena_state.allocator(), .io = std.testing.io, .ops = session.ops(), .project_dir = root } };

    const look = try agent.text("{}");
    try expect(look.len < answer_budget.ceiling);
    try has(look, "\"Jump: Space / south\"");
    try has(look, "\"text.size\"");
    try has(look, "\"changed_options\":{}");

    // Somebody's key: refused with whose it is, and nothing moved.
    const refused = try agent.text("{\"control\":\"fire\",\"input\":\"Space\"}");
    try has(refused, "\"Jump\"'s already");
    try has(refused, "swap");
    try hasNot(try agent.text("{}"), "changed)");

    const swapped = try agent.call("{\"control\":\"fire\",\"input\":\"Space\",\"way\":\"swap\"}");
    try expectEqualStrings("Space", swapped.get("control").?.object.get("keyboard").?.array.items[0].string);
    try expect(std.mem.endsWith(u8, swapped.get("kept").?.string, "player settings.json"));
    try has(try agent.text("{}"), "\"Jump: Left Ctrl / south (changed)\"");

    // A value is a word, a number or a yes: each as an agent writes it.
    try expectEqualStrings("1.5", (try agent.call("{\"option\":\"text.size\",\"value\":1.5}")).get("option").?.object.get("value").?.string);
    try expectEqualStrings("on", (try agent.call("{\"option\":\"look.invert_y\",\"value\":true}")).get("option").?.object.get("value").?.string);
    try expectEqualStrings("deutan", (try agent.call("{\"option\":\"colors\",\"value\":\"deutan\"}")).get("option").?.object.get("value").?.string);
    const wrong = try agent.text("{\"option\":\"colors\",\"value\":\"sepia\"}");
    try has(wrong, "protan");
    try std.testing.expectError(error.InvalidParams, agent.text("{\"input\":\"K\"}"));
    try std.testing.expectError(error.InvalidParams, agent.text("{\"control\":\"jump\",\"input\":\"K\",\"way\":\"push\"}"));
    try has(agent.problem, "swap, take or both");

    // In its own run nothing of the person's is touched.
    try session.ops().setPlayState(.playing);
    const own = try agent.call("{\"control\":\"jump\",\"input\":\"J\"}");
    try has(own.get("kept").?.string, "this run only");
    // What the player does at this very frame, and nothing of it at rest.
    try expect((try agent.call("{}")).get("now") == null);
    try session.ops().injectInput(.{ .kind = .key, .name = "J", .frames = 3 });
    try session.ops().step(1);
    try has(try agent.text("{}"), "\"now\":[\"jump: down\"]");
    try session.ops().setPlayState(.stopped);
    try hasNot(try agent.text("{}"), "\"Jump: J");

    // A button held for something that takes its time says how far it is.
    try session.ops().setInputMap(.{ .action = "charge", .keys = &.{"F"}, .extras = .{ .trigger = .hold, .seconds = 0.3 } });
    try session.ops().setPlayState(.playing);
    try session.ops().injectInput(.{ .kind = .key, .name = "F", .frames = 60 });
    try session.ops().step(12);
    try has(try agent.text("{\"control\":\"charge\"}"), "\"charge: held 0.20 of 0.30 s\"");
    try session.ops().step(12);
    try has(try agent.text("{}"), "\"charge: down\"");
    try session.ops().setPlayState(.stopped);
    try expect((try agent.call("{}")).get("now") == null);

    const everything = try agent.call("{\"detail\":true}");
    try expect(everything.get("options").?.array.items.len > 20);
    try expect(everything.get("options").?.array.items[0].object.get("takes") != null);
    try expect((try agent.text("{\"reset\":\"all\"}")).len < answer_budget.ceiling);
    try hasNot(try agent.text("{}"), "changed)");
}
