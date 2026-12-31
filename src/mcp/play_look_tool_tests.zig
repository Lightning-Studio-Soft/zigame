//! The `play_look` tool as the agent calls it (`tools.call` through `Session.agentOps`), on a
//! template with a renderer that draws one flat colour: how its arguments are read, what the
//! answer's blocks are, and what a refusal and a failure half way say.
const std = @import("std");
const api = @import("../ops/api.zig");
const picture_errors = @import("../ops/picture_errors.zig");
const tools = @import("tools.zig");
const answer_budget = @import("answer_budget.zig");
const ops_mod = @import("../ops/ops.zig");
const World = @import("../ecs/world.zig").World;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Flat = struct {
    fn render(_: *anyopaque, gpa: std.mem.Allocator, _: *const World, _: api.CameraChoice, width: u32, height: u32, _: f32) anyerror![]u8 {
        const pixels = try gpa.alloc(u8, @as(usize, width) * height * 4);
        @memset(pixels, 200);
        return pixels;
    }
    const vtable = ops_mod.Renderer.VTable{ .render = render };
    var ctx: u8 = 0;
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *ops_mod.Session,
    arena_state: std.heap.ArenaAllocator,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "top_down_2d", "proj", .{ .git = false });
        project.deinit();
        const session = try ops_mod.Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        session.setRenderer(.{ .ctx = @ptrCast(&Flat.ctx), .vtable = &Flat.vtable });
        return .{ .tmp = tmp, .root = root, .session = session, .arena_state = .init(allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// The answer's content blocks, or the words of an argument the tool does not take.
    fn call(self: *Fixture, tool: []const u8, arguments_json: []const u8, problem: *[]const u8) ![]const std.json.Value {
        const scratch = self.arena_state.allocator();
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, scratch, arguments_json, .{});
        var document: std.Io.Writer.Allocating = .init(scratch);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        const ctx: tools.Context = .{ .arena = scratch, .io = std.testing.io, .ops = self.session.agentOps(), .project_dir = self.root };
        try tools.call(ctx, tool, arguments.object, &out, problem);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, scratch, document.written(), .{});
        problem.* = if (parsed.object.get("isError") != null) "isError" else "";
        return parsed.object.get("content").?.array.items;
    }
};

fn kindOf(block: std.json.Value) []const u8 {
    return block.object.get("type").?.string;
}

fn textOf(block: std.json.Value) []const u8 {
    return block.object.get("text").?.string;
}

test "play_look answers a line a moment, then a caption and a picture for each look" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var problem: []const u8 = "";
    const content = try fixture.call("play_look",
        \\{"moments":[
        \\  {"input":["right:hold",{"kind":"key","name":"Space","player":2}],"frames":30,"name":"run"},
        \\  {"input":"right:release","frames":10,"look":[],"read":"Player.Transform.position","perf":true},
        \\  {"frames":5,"look":["game","editor"]}
        \\],"width":64,"height":36}
    , &problem);
    try expectEqualStrings("", problem);
    // The report, then three pictures with a caption each.
    try expectEqual(@as(usize, 1 + 2 * 3), content.len);
    const said = textOf(content[0]);
    try expect(std.mem.startsWith(u8, said, "3 of 3 moments, frame 0 to 45; the game is now stopped."));
    try expect(std.mem.indexOf(u8, said, "\n1 run: frame 30 (+30)") != null);
    try expect(std.mem.indexOf(u8, said, "  Player.Transform.position = [") != null);
    try expect(std.mem.indexOf(u8, said, "ms a frame") != null);
    try expect(std.mem.startsWith(u8, textOf(content[1]), "1 run, frame 30, game: .zigame/screenshots/"));
    try expectEqualStrings("image", kindOf(content[2]));
    try expectEqualStrings("image/png", content[2].object.get("mimeType").?.string);
    try expect(std.mem.indexOf(u8, textOf(content[5]), "3, frame 45, editor: ") != null);
    try expect(said.len < answer_budget.ceiling);

    // One sheet: one picture.
    const sheet = try fixture.call("play_look", "{\"moments\":[{\"frames\":5},{\"frames\":5},{\"frames\":5}],\"width\":64,\"height\":36,\"sheet\":true}", &problem);
    try expectEqual(@as(usize, 3), sheet.len);
    try expect(std.mem.indexOf(u8, textOf(sheet[1]), "2 to a row") != null);
    try expectEqualStrings("image", kindOf(sheet[2]));
}

test "play_look takes the command line's words for a moment, as /play_look sends them" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var problem: []const u8 = "";
    const content = try fixture.call("play_look", "{\"moments\":[\"30 right:hold name=run\",\"5 look=none\"],\"width\":64,\"height\":36,\"end\":\"paused\"}", &problem);
    try expectEqualStrings("", problem);
    try expectEqual(@as(usize, 3), content.len);
    try expect(std.mem.indexOf(u8, textOf(content[0]), "the game is now paused") != null);
    // On from where it was left.
    const on = try fixture.call("play_look", "{\"moments\":[{\"frames\":5,\"look\":[]}],\"from\":\"here\"}", &problem);
    try expect(std.mem.startsWith(u8, textOf(on[0]), "1 of 1 moments, frame 35 to 40; the game is now paused."));
}

test "play_look names the word it does not take, and which moment failed" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var problem: []const u8 = "";
    const cases = [_]struct { arguments: []const u8, says: []const u8 }{
        .{ .arguments = "{}", .says = "missing \"moments\"" },
        .{ .arguments = "{\"moments\":[{\"frame\":30}]}", .says = "moment 1 has no \"frame\"" },
        .{ .arguments = "{\"moments\":[{},{\"input\":[\"jump:soon\"]}]}", .says = "moment 2: \"jump:soon\"" },
        .{ .arguments = "{\"moments\":[\"30 jump:soon\"]}", .says = "moment 1: \"jump:soon\"" },
        .{ .arguments = "{\"moments\":[{\"input\":[{\"kind\":\"wheel\"}]}]}", .says = "\"kind\" must be" },
        .{ .arguments = "{\"moments\":[{}],\"from\":\"there\"}", .says = "start or here" },
        .{ .arguments = "{\"moments\":[{}],\"end\":\"over\"}", .says = "stopped, paused or playing" },
    };
    for (cases) |case| {
        try std.testing.expectError(error.InvalidParams, fixture.call("play_look", case.arguments, &problem));
        try expect(std.mem.indexOf(u8, problem, case.says) != null);
    }
    // Refused by the op, before the game is touched: an error in words.
    const refused = try fixture.call("play_look", "{\"moments\":[{\"look\":[\"Tower\"]}]}", &problem);
    try expectEqualStrings("isError", problem);
    try expect(std.mem.indexOf(u8, textOf(refused[0]), "no camera called \"Tower\"") != null);
    // Half way: an answer, with the pictures there are.
    const half = try fixture.call("play_look", "{\"moments\":[{\"frames\":5},{\"input\":[\"no_such_action\"]},{}],\"width\":64,\"height\":36}", &problem);
    try expectEqualStrings("", problem);
    try expect(std.mem.startsWith(u8, textOf(half[0]), "Moment 2 of 3 FAILED: "));
    try expect(std.mem.indexOf(u8, textOf(half[0]), "no_such_action") != null);
    try expectEqualStrings("image", kindOf(half[2]));
}

/// A graphics card that refuses every picture.
const Refusing = struct {
    fn render(_: *anyopaque, _: std.mem.Allocator, _: *const World, _: api.CameraChoice, _: u32, _: u32, _: f32) anyerror![]u8 {
        return error.CardRefused;
    }
    const vtable = ops_mod.Renderer.VTable{ .render = render };
};

test "a picture the graphics card refuses is an error that says what to do, from every tool that takes one" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.session.setRenderer(.{ .ctx = @ptrCast(&Flat.ctx), .vtable = &Refusing.vtable });
    for ([_][2][]const u8{
        .{ "screenshot", "{}" },
        .{ "capture", "{}" },
        .{ "probe_pixels", "{}" },
    }) |case| {
        var problem: []const u8 = "";
        const answer = try fixture.call(case[0], case[1], &problem);
        try expectEqualStrings("isError", problem);
        try expect(std.mem.indexOf(u8, textOf(answer[0]), picture_errors.refused) != null);
    }
    var problem: []const u8 = "";
    const half = try fixture.call("play_look", "{\"moments\":[{\"frames\":5}],\"width\":64,\"height\":36}", &problem);
    try expect(std.mem.indexOf(u8, textOf(half[0]), picture_errors.refused) != null);
}
