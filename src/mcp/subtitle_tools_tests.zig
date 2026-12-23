//! `subtitles` on a real session: an agent gives a sound its words, is told
//! what cannot be done, and reads a game full of voices in a few lines.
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
    failed: bool = false,

    fn text(self: *Caller, arguments_json: []const u8) ![]const u8 {
        const arena = self.ctx.arena;
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        try tools.call(self.ctx, "subtitles", arguments.object, &out, &self.problem);
        const reply = try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
        self.failed = if (reply.object.get("isError")) |flag| flag == .bool and flag.bool else false;
        return reply.object.get("content").?.array.items[0].object.get("text").?.string;
    }
};

test "an agent gives a sound its words and a speaker a colour, and is told what cannot be done" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Voices", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    try session.project.writeFile("assets/voice/gate.wav", "not a real recording");
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var caller: Caller = .{ .ctx = .{ .ops = session.agentOps(), .arena = arena, .io = std.testing.io } };

    try expectEqualStrings(
        "{\"place\":\"bottom\",\"speakers\":[],\"sounds\":[],\"count\":0,\"without_words\":[\"assets/voice/gate.wav\"]}",
        try caller.text("{}"),
    );
    try expectEqualStrings(
        "{\"sound\":\"assets/voice/gate.wav\",\"lines\":[{\"at\":0,\"text\":\"The gate is open.\",\"speaker\":\"Mira\",\"seconds\":0}]}",
        try caller.text("{\"sound\":\"assets/voice/gate.wav\",\"text\":\"The gate is open.\",\"speaker\":\"Mira\"}"),
    );
    try expectEqualStrings(
        "{\"speaker\":{\"speaker\":\"Mira\",\"name\":\"Mira\",\"color\":\"#ffd37a\"}}",
        try caller.text("{\"speaker\":\"Mira\",\"color\":\"#ffd37a\"}"),
    );
    try expect(!caller.failed);
    try expect(std.mem.indexOf(u8, try caller.text("{\"sound\":\"assets/voice/gate.wav\",\"text\":\"\"}"), "no words") != null);
    try expect(caller.failed);

    // The sound a call names is that one, however it is written, and none that only ends the same.
    _ = try caller.text("{\"sound\":\"assets/a_gate.wav\",\"text\":\"Not this one.\"}");
    try expect(std.mem.startsWith(u8, try caller.text("{\"sound\":\"gate.wav\",\"text\":\"This one.\"}"), "{\"sound\":\"assets/gate.wav\",\"lines\":[{\"at\":0,\"text\":\"This one.\""));
    try expect(std.mem.startsWith(u8, try caller.text("{\"sound\":\"voice\\\\gate.wav\"}"), "{\"sound\":\"assets/voice/gate.wav\",\"lines\":[{\"at\":0,\"text\":\"The gate is open.\""));

    // Two hundred voices are a count and as many as fit.
    var file: std.Io.Writer.Allocating = .init(arena);
    try file.writer.writeAll("{\"sounds\":{");
    for (0..200) |index| {
        try file.writer.print("{s}\"assets/voice/line_{d}.wav\":{{\"speaker\":\"Mira\",\"lines\":[\"The first of the things she says here.\",{{\"at\":3,\"text\":\"And another.\"}}]}}", .{ if (index == 0) "" else ",", index });
        const path = try std.fmt.allocPrint(arena, "assets/steps/step_{d}.wav", .{index});
        try session.project.writeFile(path, "not a real recording");
    }
    try file.writer.writeAll("}}");
    try session.project.writeFile("subtitles.json", file.written());
    const short = try caller.text("{}");
    try expect(short.len < answer_budget.ceiling);
    try expect(std.mem.indexOf(u8, short, "\"count\":200") != null);
    try expect(std.mem.indexOf(u8, short, "assets/voice/line_0.wav: Mira: The first of the things she says here. (and 1 more line) (no such file yet)") != null);
    try expect(std.mem.indexOf(u8, short, "\"more_without_words\":") != null);
    const whole = try caller.text("{\"detail\":true}");
    try expectEqual(@as(usize, 200), std.mem.count(u8, whole, "And another."));
    try expectEqual(@as(usize, 200), std.mem.count(u8, whole, "assets/steps/step_"));
}
