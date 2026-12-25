//! `make_body` and `get_body` on a real project: a body fitted to a skinned
//! model and saved beside it with one checkpoint, read back as it is, a
//! corrected file never written over unasked, and every refusal in words.
const std = @import("std");
const test_project = @import("../project/test_project.zig");
const bones_fixture = @import("../animation/bones_fixture.zig");
const climb = @import("../animation/climb_fixture.zig");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const body_ops = @import("body_ops.zig");

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const climber = "assets/climber.glb";
const crate = "assets/crate.gltf";

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        try test_project.createWithGit(root, "empty", "BodyOps");
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const glb = try climb.climberGlb(allocator);
        defer allocator.free(glb);
        try session.project.writeFile(climber, glb);
        try session.project.writeFile(crate, "{\"asset\": {\"version\": \"2.0\"}, \"nodes\": [{\"name\": \"Crate\"}], \"scenes\": [{\"nodes\": [0]}]}");
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn make(self: *Fixture, request: api.MakeBodyRequest) !api.BodyReport {
        return self.session.ops().makeBody(allocator, request);
    }

    fn get(self: *Fixture, model: []const u8) !api.BodyReport {
        return self.session.ops().getBody(allocator, .{ .model = model });
    }

    fn file(self: *Fixture) ![]u8 {
        return self.session.project.readFile(allocator, climber ++ ".body.json", 1 << 20);
    }

    /// How many `edit:` checkpoints speak of a body.
    fn checkpoints(self: *Fixture) !usize {
        const log = try self.session.ops().history(allocator, .{});
        defer log.deinit();
        var count: usize = 0;
        for (log.checkpoints) |checkpoint| {
            if (checkpoint.kind == .direct_edit and std.mem.eql(u8, checkpoint.caption, "Fitted a body to " ++ climber)) count += 1;
        }
        return count;
    }
};

fn partOf(report: *const api.BodyReport, bone: []const u8) ?*const api.BodyPart {
    for (report.parts) |*part| if (std.mem.eql(u8, part.bone, bone)) return part;
    return null;
}

test "make_body fits a body, saves it beside the model with one checkpoint, and get_body reads the same" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var made = try fixture.make(.{ .model = climber });
    defer made.deinit();
    try expectEqualStrings("", made.refused);
    try expect(made.ok and made.written);
    try expectEqualStrings(climber ++ ".body.json", made.file);
    try expectEqualStrings("2 legs, 2 arms, a head", made.skeleton);
    try expectEqual(@as(usize, 0), made.problems.len);
    try expect(made.parts.len >= 11 and made.mass > 35 and made.mass < 90 and made.height > 1.5 and made.height < 2);
    try expectEqualStrings("", made.parts[0].above);
    const shin = partOf(&made, "LeftShin").?;
    try expectEqualStrings("LeftThigh", shin.above);
    try expectEqualStrings("capsule", shin.shape);
    try expect(shin.bend[1] > 100 and shin.size[1] > 3 * shin.size[0] and shin.bones >= 1);
    // A hand moves its fingers too.
    try expect(partOf(&made, "LeftHand").?.bones > 5);
    try expectEqual(@as(usize, 1), try fixture.checkpoints());

    var read = try fixture.get(climber);
    defer read.deinit();
    try expect(read.ok and !read.written);
    var made_text: std.Io.Writer.Allocating = .init(allocator);
    defer made_text.deinit();
    var read_text: std.Io.Writer.Allocating = .init(allocator);
    defer read_text.deinit();
    try body_ops.writeText(&made_text.writer, &made);
    try body_ops.writeText(&read_text.writer, &read);
    try expectEqualStrings(made_text.written(), read_text.written());
    // The body file is answered for as well as its model.
    var by_file = try fixture.get(climber ++ ".body.json");
    defer by_file.deinit();
    try expect(by_file.ok);
    // It belongs to its model: not an asset of its own, and gone with it.
    const assets = try fixture.session.ops().listAssets(allocator);
    defer Session.freeAssetSummaries(allocator, assets);
    for (assets) |asset| try expect(!std.mem.endsWith(u8, asset.path, ".body.json"));
    try fixture.session.ops().removeAsset(.{ .path = climber });
    try expect(!fixture.session.project.exists(climber ++ ".body.json"));
}

test "a model with more limbs than a body has parts: make_body and get_body say how many have none" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    try fixture.session.project.writeFile("assets/spiky.glb", try bones_fixture.glb(arena.allocator(), try bones_fixture.spiked(arena.allocator(), 30, 1.5, 0.93), &.{}));
    for (0..2) |round| {
        var report = if (round == 0) try fixture.make(.{ .model = "assets/spiky.glb" }) else try fixture.get("assets/spiky.glb");
        defer report.deinit();
        try expect(report.ok);
        try expectEqual(32, report.parts.len);
        try expectEqual(9, report.stiff_limbs);
        var text: std.Io.Writer.Allocating = .init(allocator);
        defer text.deinit();
        try body_ops.writeText(&text.writer, &report);
        try expect(std.mem.indexOf(u8, text.written(), "9 limbs have no part and go stiff with what they hang from (a body has at most 32)") != null);
    }
}

test "a body that is there is written over only when asked, and weighs what was asked" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var first = try fixture.make(.{ .model = climber, .mass = 80 });
    defer first.deinit();
    try std.testing.expectApproxEqAbs(@as(f32, 80), first.mass, 0.5);
    const before = try fixture.file();
    defer allocator.free(before);

    var second = try fixture.make(.{ .model = climber });
    defer second.deinit();
    try expect(!second.ok and !second.written);
    try expectEqualStrings(climber ++ ".body.json is there already, and may have been corrected by hand: replace fits it again", second.refused);
    const kept = try fixture.file();
    defer allocator.free(kept);
    try expectEqualStrings(before, kept);
    try expectEqual(@as(usize, 1), try fixture.checkpoints());

    var third = try fixture.make(.{ .model = climber, .mass = 120, .replace = true });
    defer third.deinit();
    try expect(third.ok and third.written);
    try std.testing.expectApproxEqAbs(@as(f32, 120), third.mass, 0.5);
}

test "get_body names the mistakes in a corrected file with their lines" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.session.project.writeFile(climber ++ ".body.json",
        \\{"parts": [
        \\  {"bone": "Hips", "shape": "box", "from": [0, 0.93, 0], "to": [0, 1.07, 0], "width": 0.28, "depth": 0.18, "mass": 9},
        \\  {"bone": "LeftTigh", "from": [0.1, 0.9, 0], "to": [0.1, 0.55, 0], "radius": 0.06, "mass": 7},
        \\  {"bone": "RightThigh", "from": [-0.1, 0.9, 0], "to": [-0.1, 0.55, 0], "radius": 0.06, "mass": 7, "bend": [40, -10]}
        \\]}
    );
    var report = try fixture.get(climber);
    defer report.deinit();
    try expect(report.ok);
    try expectEqual(@as(usize, 2), report.parts.len);
    try expectEqual(@as(usize, 2), report.problems.len);
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try body_ops.writeText(&text.writer, &report);
    try expect(std.mem.indexOf(u8, text.written(), "error (line 3): the model has no bone \"LeftTigh\" (did you mean \"LeftThigh\"?): its part is left out\n") != null);
    try expect(std.mem.indexOf(u8, text.written(), "warning (line 4): \"RightThigh\" has a range the wrong way round") != null);
    try expect(std.mem.indexOf(u8, text.written(), "RightThigh on Hips: capsule 0.47 long, 0.12 thick, 7.0 kg, bend -10..40\n") != null);
    // The same as JSON, for `--json`.
    var document: std.Io.Writer.Allocating = .init(allocator);
    defer document.deinit();
    var json: std.json.Stringify = .{ .writer = &document.writer };
    try body_ops.writeJson(&json, &report);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, document.written(), .{});
    defer parsed.deinit();
    try expectEqual(@as(i64, 3), parsed.value.object.get("problems").?.array.items[0].object.get("line").?.integer);
}

test "make_body and get_body refuse in words, and write nothing" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "assets/gone.glb", "there is no assets/gone.glb" },
        .{ "cube", "cube is not a model under assets/ (a .glb or .gltf)" },
        .{ "../secret.glb", "../secret.glb is not a model under assets/ (a .glb or .gltf)" },
        .{ crate, crate ++ " has no skeleton: a body's parts follow a skinned model's bones, and a model without any falls as one RigidBody" },
    };
    for (cases) |case| {
        for ([_]bool{ true, false }) |making| {
            var report = if (making) try fixture.make(.{ .model = case[0] }) else try fixture.get(case[0]);
            defer report.deinit();
            try expect(!report.ok and !report.written);
            try expectEqualStrings(case[1], report.refused);
        }
    }
    var none = try fixture.get(climber);
    defer none.deinit();
    try expectEqualStrings(climber ++ " has no body yet: make_body fits one to it", none.refused);
    var heavy = try fixture.make(.{ .model = climber, .mass = -3 });
    defer heavy.deinit();
    try expectEqualStrings("mass is the whole body's in kilograms, or 0 to weigh it by its size, not -3", heavy.refused);
    try expect(!fixture.session.project.exists(climber ++ ".body.json"));
    try expectEqual(@as(usize, 0), try fixture.checkpoints());
}
