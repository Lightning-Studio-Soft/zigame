//! `borrow_clips` on a real session (docs/RENDERING.md → "Clips from another
//! model"): a walk made for one figure plays on another at once, the file it
//! writes keeps what was corrected by hand, one checkpoint each time, and every
//! refusal is in words with nothing changed.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const clip_ops = @import("clip_ops.zig");
const test_project = @import("../project/test_project.zig");
const components = @import("../components/mod.zig");
const figures = @import("../animation/figure_fixture.zig");

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const stocky = "assets/stocky.glb";
const hero = "assets/hero.glb";
const file = stocky ++ ".clips.json";

/// The three figures in a project.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init(git: bool) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        {
            if (git) try test_project.createWithGit(root, "empty", "proj");
            var project = if (git) try ops_mod.Project.open(allocator, root) else try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
            defer project.deinit();
            for ([_]struct { []const u8, *const fn (std.mem.Allocator) anyerror![]u8 }{
                .{ hero, figures.heroGlb }, .{ stocky, figures.stockyGlb }, .{ "assets/strider.glb", figures.striderGlb },
            }) |figure| {
                const glb = try figure[1](allocator);
                defer allocator.free(glb);
                try project.writeFile(figure[0], glb);
            }
        }
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn borrow(self: *Fixture, request: api.BorrowClipsRequest) !api.BorrowClipsReport {
        return self.session.ops().borrowClips(allocator, request);
    }

    /// `request`, which must be answered, and what the file then says.
    fn expectFile(self: *Fixture, request: api.BorrowClipsRequest, text: []const u8) !void {
        var report = try self.borrow(request);
        defer report.deinit();
        errdefer std.debug.print("\nrefused: {s}\n", .{report.refused});
        try expect(report.ok and report.written);
        if (text.len == 0) return expect(!self.session.project.exists(file));
        const there = try self.session.project.readFile(allocator, file, 1 << 16);
        defer allocator.free(there);
        try expectEqualStrings(text, there);
    }

    /// The reason `request` is refused, checked to have changed nothing.
    fn refused(self: *Fixture, request: api.BorrowClipsRequest, words: []const u8) !void {
        const before = self.session.project.readFile(allocator, file, 1 << 16) catch try allocator.dupe(u8, "");
        defer allocator.free(before);
        var report = try self.borrow(request);
        defer report.deinit();
        const after = self.session.project.readFile(allocator, file, 1 << 16) catch try allocator.dupe(u8, "");
        defer allocator.free(after);
        if (report.ok or report.written) return error.TestUnexpectedResult;
        try expectEqualStrings(words, report.refused);
        try expectEqualStrings(before, after);
    }
};

test "a clip borrowed plays by its name on the next frame, and is one checkpoint" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    const session = fixture.session;
    const ops = session.ops();
    const figure = try ops.spawn(.{ .name = "Figure", .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"" ++ stocky ++ "\"},\"Animator\":{\"clip\":\"Go\"}}" });
    try expect(session.animation_library.get(stocky).?.model.findAnimation("Go") == null);
    var report = try fixture.borrow(.{ .model = stocky, .from = hero, .clips_json = "{\"Go\":\"Walk\"}" });
    defer report.deinit();
    errdefer std.debug.print("\nrefused: {s}\n", .{report.refused});
    try expect(report.ok and report.written);
    try expectEqualStrings(file, report.file);
    const lender = &report.lenders[0];
    try expectEqual(@as(usize, 1), lender.clips.len);
    try expectEqualStrings("Go", lender.clips[0].name);
    try expectEqualStrings("Walk", lender.clips[0].from);
    try expect(lender.clips[0].feet_off < 0.01 and lender.stride > 0.4 and lender.stride < 0.5 and !lender.stride_said);
    try expectEqual(@as(usize, 0), lender.idle.len + lender.left_out.len + lender.bones.len);
    try std.testing.expectApproxEqAbs(@as(f32, 0.39), report.leg, 0.005);

    try expect(session.animation_library.get(stocky).?.model.findAnimation("Go") != null);
    try ops.setPlayState(.playing);
    for (0..12) |_| _ = session.advance(1.0 / 60.0);
    try expect(session.world.getComponent(figure, components.Animator).?.time > 0.1);
    var log = try ops.history(allocator, .{ .limit = 1 });
    defer log.deinit();
    try expectEqualStrings("assets/stocky.glb borrows clips of assets/hero.glb", log.checkpoints[0].caption);
}

test "what is asked for joins what the file says, and null takes a correction back" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    const from = "{\n  \"" ++ hero ++ "\": {";
    try fixture.expectFile(.{ .model = "stocky.glb", .from = hero, .clips_json = "[\"Walk\"]" }, from ++ "\n    \"clips\": {\n      \"Walk\": \"Walk\"\n    }\n  }\n}\n");
    try fixture.expectFile(.{ .model = stocky, .from = hero, .clips_json = "{\"Go\":\"Walk\"}", .bones_json = "{\"spine_02\":\"Chest\",\"ball_l\":\"\"}", .turns_json = "{\"head\":[0,5,0]}", .stride = 0.5, .hands = false }, from ++
        \\
        \\    "clips": {
        \\      "Walk": "Walk",
        \\      "Go": "Walk"
        \\    },
        \\    "bones": {
        \\      "spine_02": "Chest",
        \\      "ball_l": ""
        \\    },
        \\    "turns": {
        \\      "head": [0, 5, 0]
        \\    },
        \\    "stride": 0.5,
        \\    "hands": false
        \\  }
        \\}
        \\
    );
    // The clip it is asked for goes, the rest stays; then the corrections.
    try fixture.expectFile(.{ .model = stocky, .from = hero, .clips_json = "[\"Walk\"]", .remove = true, .checkpoint = false }, from ++
        \\
        \\    "clips": {
        \\      "Go": "Walk"
        \\    },
        \\    "bones": {
        \\      "spine_02": "Chest",
        \\      "ball_l": ""
        \\    },
        \\    "turns": {
        \\      "head": [0, 5, 0]
        \\    },
        \\    "stride": 0.5,
        \\    "hands": false
        \\  }
        \\}
        \\
    );
    try fixture.expectFile(.{ .model = stocky, .from = hero, .bones_json = "{\"spine_02\":null,\"ball_l\":null}", .turns_json = "{\"head\":null}", .stride = 0, .hands = true }, from ++ "\n    \"clips\": {\n      \"Go\": \"Walk\"\n    }\n  }\n}\n");
    try fixture.expectFile(.{ .model = stocky, .from = hero, .remove = true }, "");
    try expect(fixture.session.animation_library.get(stocky).?.model.findAnimation("Go") == null);
    // Asked for nothing in particular, every clip of it; and one more by
    // another name leaves the others.
    try fixture.expectFile(.{ .model = stocky, .from = hero }, "{\n  \"" ++ hero ++ "\": {}\n}\n");
    var more = try fixture.borrow(.{ .model = stocky, .from = hero, .clips_json = "{\"Go\":\"Walk\"}" });
    defer more.deinit();
    try expectEqual(@as(usize, 7), more.lenders[0].clips.len);
}

test "with the model alone it only reads, and says which bone follows which" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    {
        var none = try fixture.borrow(.{ .model = stocky });
        defer none.deinit();
        try expect(none.ok and !none.written and none.lenders.len == 0);
        var text: std.Io.Writer.Allocating = .init(allocator);
        defer text.deinit();
        try clip_ops.writeText(&text.writer, &none, false);
        try expectEqualStrings(stocky ++ " borrows no clips\n", text.written());
    }
    // A file written by hand: a model that isn't there, and one with a tail.
    try fixture.session.project.writeFile("assets/strider.glb.clips.json", "{\"assets/nobody.glb\": {}, \"" ++ hero ++ "\": {\"clips\": {\"Stand\": \"Idle\", \"Fly\": \"Fly\", \"Walk\": \"Walk\"}}}");
    var report = try fixture.borrow(.{ .model = "assets/strider.glb", .detail = true });
    defer report.deinit();
    try expect(report.ok and !report.written);
    try expectEqualStrings("there is no such model", report.lenders[0].refused);
    const lender = &report.lenders[1];
    try expectEqual(@as(usize, 1), lender.clips.len);
    try expectEqualStrings("Tail1", lender.idle[0]);
    try expectEqualStrings("\"Fly\": assets/hero.glb has no clip \"Fly\"", lender.left_out[0]);
    try expectEqualStrings("\"Walk\": assets/strider.glb has one by that name already", lender.left_out[1]);
    const neck = for (lender.bones) |*bone| {
        if (std.mem.eql(u8, bone.bone, "Neck2")) break bone;
    } else return error.TestUnexpectedResult;
    try expectEqualStrings("Chest", neck.follows);
    try expectEqualStrings("Neck", neck.next);
    try expect(neck.share > 0.3 and neck.share < 0.7);
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try clip_ops.writeText(&text.writer, &report, true);
    try expect(std.mem.indexOf(u8, text.written(), "    LeftShin follows LeftLeg (by place)\n") != null);
    text.clearRetainingCapacity();
    var json: std.json.Stringify = .{ .writer = &text.writer };
    try clip_ops.writeJson(&json, &report);
    const read = try std.json.parseFromSlice(std.json.Value, allocator, text.written(), .{});
    defer read.deinit();
    try expectEqual(@as(usize, 2), read.value.object.get("lenders").?.array.items.len);
}

test "what it won't do is said, and nothing changes" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    try fixture.expectFile(.{ .model = stocky, .from = hero, .clips_json = "[\"Walk\"]" }, "{\n  \"" ++ hero ++ "\": {\n    \"clips\": {\n      \"Walk\": \"Walk\"\n    }\n  }\n}\n");
    try fixture.session.project.writeFile("assets/crate.glb", @embedFile("../assets/fixtures/blender-sparse-shape-key.glb"));
    for ([_]struct { api.BorrowClipsRequest, []const u8 }{
        .{ .{ .model = "assets/nobody.glb" }, "assets/nobody.glb: there is no such model" },
        .{ .{ .model = "../hero.glb" }, "../hero.glb is not a model under assets/ (a .glb or .gltf)" },
        .{ .{ .model = "assets/crate.glb", .from = hero }, "assets/crate.glb has no skeleton, so it plays no clip of another's" },
        .{ .{ .model = stocky, .from = "assets/crate.glb" }, "assets/crate.glb has no clips to lend" },
        .{ .{ .model = stocky, .from = stocky }, stocky ++ " has its own clips already: from names another model" },
        .{ .{ .model = stocky, .clips_json = "[\"Walk\"]" }, "from names the model whose clips they are" },
        .{ .{ .model = stocky, .from = hero, .clips_json = "{\"Go\":\"Wlak\"}" }, "assets/hero.glb has no clip \"Wlak\"; did you mean \"Walk\"?" },
        .{ .{ .model = stocky, .from = hero, .clips_json = "{\"Rest\":\"Idle\"}" }, "assets/stocky.glb has a clip \"Rest\" of its own, and that is what would play: give the borrowed one another name, like {\"Rest 2\": \"Idle\"}" },
        .{ .{ .model = stocky, .from = "assets/strider.glb", .clips_json = "[\"Walk\"]" }, "\"Walk\" is borrowed from assets/hero.glb already: give this one another name" },
        .{ .{ .model = stocky, .from = hero, .clips_json = "[3]" }, "clips is {\"Walk\": \"walk_forward\"}, each clip by its name here and there, or a list of names" },
        .{ .{ .model = stocky, .from = hero, .bones_json = "{\"spine_2\":\"Chest\"}" }, "assets/stocky.glb has no bone \"spine_2\"; did you mean \"spine_02\"?" },
        .{ .{ .model = stocky, .from = hero, .bones_json = "{\"spine_02\":\"Chst\"}" }, "assets/hero.glb has no bone \"Chst\"; did you mean \"Chest\"?" },
        .{ .{ .model = stocky, .from = hero, .turns_json = "{\"head\":[0,5]}" }, "turns is {\"LeftArm\": [0, 0, 6]}, degrees about the model's axes a bone is turned by on top, or null for none" },
        .{ .{ .model = stocky, .from = hero, .stride = 5000 }, "\"assets/hero.glb\" \"stride\": 0.001 to 1000" },
        .{ .{ .model = stocky, .from = "assets/strider.glb", .remove = true }, "assets/stocky.glb borrows nothing of assets/strider.glb" },
        .{ .{ .model = stocky, .from = hero, .clips_json = "[\"Run\"]", .remove = true }, "not every one of those is borrowed from assets/hero.glb" },
    }) |case| try fixture.refused(case[0], case[1]);
    // A file broken by hand is not written over.
    try fixture.session.project.writeFile(file, "{\n\"" ++ hero ++ "\": {\"stride\": \"long\"}}");
    try fixture.refused(.{ .model = stocky, .from = hero }, file ++ ", line 2: \"assets/hero.glb\" \"stride\": a number over 0: how long its steps are beside the other's");
    // Nor one that says more than this zigame knows, which it reads all the same.
    try fixture.session.project.writeFile(file, "{\n\"" ++ hero ++ "\": {\"clips\": {\"Go\": \"Walk\"}, \"mood\": 1}}");
    var read = try fixture.borrow(.{ .model = stocky });
    defer read.deinit();
    try expectEqualStrings("", read.refused);
    try expectEqualStrings("Go", read.lenders[0].clips[0].name);
    try fixture.refused(.{ .model = stocky, .from = hero, .clips_json = "[\"Crawl\"]" }, file ++ " has \"assets/hero.glb\" \"mood\", which this zigame doesn't know and writing the file would lose: correct it, or use the zigame that wrote it");
}
