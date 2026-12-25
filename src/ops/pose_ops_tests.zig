//! `pose_bones` on a real session (docs/RENDERING.md → "Bones turned by
//! hand"): bones turned and let go, over the clips and added to them, a limb
//! handed over, a pose kept in its file with one checkpoint and played by its
//! name, how the character stands, and every refusal in words with nothing
//! changed.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const pose_ops = @import("pose_ops.zig");
const test_project = @import("../project/test_project.zig");
const components = @import("../components/mod.zig");
const bones_fixture = @import("../animation/bones_fixture.zig");
const climb = @import("../animation/climb_fixture.zig");

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The climber under a parent, with a hand that can reach.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    hero: api.Entity,
    model: api.Entity,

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
            const glb = try climb.climberGlb(allocator);
            defer allocator.free(glb);
            try project.writeFile("assets/climber.glb", glb);
        }
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const ops = session.ops();
        const hero = try ops.spawn(.{ .name = "Hero", .components_json = "{\"Transform\":{}}" });
        const model = try ops.spawn(.{ .name = "Model", .parent = hero, .components_json =
            \\{"Transform":{},"MeshRenderer":{"mesh":"assets/climber.glb"},"Animator":{"clip":"Idle"},
            \\ "LimbIk":{"limbs":[{"name":"Left","bone":"LeftHand","fade":0.2}]}}
        });
        return .{ .tmp = tmp, .root = root, .session = session, .hero = hero, .model = model };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn pose(self: *Fixture, request: api.PoseBonesRequest) !api.PoseBonesReport {
        return self.session.ops().poseBones(allocator, request);
    }

    /// The reason `request` is refused, checked to have changed nothing.
    fn refused(self: *Fixture, request: api.PoseBonesRequest, words: []const u8) !void {
        const before = try self.scene();
        defer allocator.free(before);
        var report = try self.pose(request);
        defer report.deinit();
        const after = try self.scene();
        defer allocator.free(after);
        if (report.ok or std.mem.indexOf(u8, report.refused, words) == null) {
            std.debug.print("\nrefused: \"{s}\", wanted \"{s}\"\n", .{ report.refused, words });
            return error.TestUnexpectedResult;
        }
        try expect(!report.changed and !report.saved);
        try expectEqualStrings(before, after);
    }

    fn scene(self: *Fixture) ![]u8 {
        try self.session.ops().saveScene("scenes/main.json");
        return self.session.project.readFile(allocator, "scenes/main.json", 1 << 20);
    }

    fn rows(self: *Fixture) []const components.PosedBone {
        const posed = self.session.world.getComponent(self.model, components.PosedBones) orelse return &.{};
        return posed.list();
    }
};

fn standing(report: *const api.PoseBonesReport, bone: []const u8) ?api.StandingBone {
    for (report.bones) |row| if (std.mem.eql(u8, row.bone, bone)) return row;
    return null;
}

fn near(wanted: f32, is: f32) !void {
    try std.testing.expectApproxEqAbs(wanted, is, 0.05);
}

test "pose_bones turns bones over the clip and on top of it, and lets them go" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();

    // Asked of what the model is under, it finds the model; alone it reads.
    var read = try fixture.pose(.{ .entity = fixture.hero });
    defer read.deinit();
    try expect(read.ok and !read.changed and read.turned.len == 0);
    try expectEqual(fixture.model, read.entity);
    try expectEqualStrings("assets/climber.glb", read.model);
    try expect(read.bones.len > 10 and read.bones.len < read.bone_count);
    for (read.bones) |*bone| try expect(bone.past < 1);
    const spine = standing(&read, "Spine").?;

    var turned = try fixture.pose(.{ .entity = fixture.hero, .bones_json =
        \\{"Head": [0, 30, 0], "Spine": {"turn": [10, 0, 0], "mode": "add"}, "LeftForearm": {"turn": [0, 0, 20], "weight": 0.5}}
    });
    defer turned.deinit();
    try expect(turned.ok and turned.changed and turned.turned.len == 3);
    try near(30, standing(&turned, "Head").?.turn[1]);
    try near(spine.turn[0] + 10, standing(&turned, "Spine").?.turn[0]);
    try expect(turned.turned[1].adds and turned.turned[2].weight == 0.5);

    // What isn't said of a bone stays as it is; null lets one go.
    var again = try fixture.pose(.{ .entity = fixture.model, .bones_json = "{\"Head\": {\"weight\": 0.25}, \"Spine\": null}" });
    defer again.deinit();
    try expectEqual(@as(usize, 2), again.turned.len);
    try expectEqualStrings("Head", again.turned[0].bone);
    try expect(again.turned[0].turn[1] == 30 and again.turned[0].weight == 0.25);

    // An elbow turned the wrong way is said to be past what its joint allows.
    var bent = try fixture.pose(.{ .entity = fixture.model, .release_all = true, .bones_json = "{\"LeftShin\": [-70, 0, 0]}" });
    defer bent.deinit();
    try expectEqual(@as(usize, 1), bent.turned.len);
    try expect(standing(&bent, "LeftShin").?.past > 30);

    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try pose_ops.writeText(&text.writer, &bent, false);
    try expect(std.mem.startsWith(u8, text.written(), "Model (entity "));
    try expect(std.mem.indexOf(u8, text.written(), "LeftShin: over [-70, 0, 0]\n") != null);
    try expect(std.mem.indexOf(u8, text.written(), "past what its joint allows") != null);
    try expect(std.mem.indexOf(u8, text.written(), "bones: detail shows the rest") != null);
    var all = try fixture.pose(.{ .entity = fixture.model, .detail = true });
    defer all.deinit();
    try expectEqual(@as(usize, all.bone_count), all.bones.len);
}

test "pose_bones keeps the pose a character stands in, in one checkpoint, and it plays by its name" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    const ops = fixture.session.ops();
    Session.freeCheckpointResult(allocator, try ops.checkpoint(allocator, .{ .summary = "the scene", .kind = .direct_edit }));

    var kept = try fixture.pose(.{ .entity = fixture.model, .bones_json = "{\"Head\": [0, 40, 0], \"LeftUpperArm\": [0, 0, 60]}", .save_as = "Look left" });
    defer kept.deinit();
    try expect(kept.ok and kept.saved and kept.poses.len == 1);
    try expectEqualStrings("Look left", kept.poses[0]);
    const log = try ops.history(allocator, .{ .limit = 1 });
    defer log.deinit();
    try expectEqualStrings("Kept the pose \"Look left\" of assets/climber.glb", log.checkpoints[0].caption);

    // Played by its name, with nothing turned by hand any more.
    try fixture.session.world.setComponent(fixture.model, components.Animator, blk: {
        var animator = components.Animator{};
        animator.setClip("Look left");
        break :blk animator;
    });
    var played = try fixture.pose(.{ .entity = fixture.model, .release_all = true, .detail = true });
    defer played.deinit();
    try expectEqual(@as(usize, 0), played.turned.len);
    try near(40, standing(&played, "Head").?.turn[1]);
    try near(60, standing(&played, "LeftUpperArm").?.turn[2]);

    // A second one beside it, and the first one kept anew.
    var second = try fixture.pose(.{ .entity = fixture.model, .bones_json = "{\"Head\": [20, 0, 0]}", .save_as = "Nod" });
    defer second.deinit();
    try expect(second.ok and second.poses.len == 2);
    var over = try fixture.pose(.{ .entity = fixture.model, .bones_json = "{\"Head\": [-20, 0, 0]}", .save_as = "Look left" });
    defer over.deinit();
    try expect(over.ok and over.poses.len == 2);
    var now = try fixture.pose(.{ .entity = fixture.model, .release_all = true, .detail = true });
    defer now.deinit();
    try near(-20, standing(&now, "Head").?.turn[0]);

    // The longest name a pose can have is one an Animator has room for.
    const long: [64]u8 = @splat('x');
    var longest = try fixture.pose(.{ .entity = fixture.model, .bones_json = "{\"Head\": [0, 25, 0]}", .save_as = long[0..63] });
    defer longest.deinit();
    try expect(longest.ok and longest.saved);
    fixture.session.world.getComponentMut(fixture.model, components.Animator).?.setClip(long[0..63]);
    var plays = try fixture.pose(.{ .entity = fixture.model, .release_all = true, .detail = true });
    defer plays.deinit();
    try near(25, standing(&plays, "Head").?.turn[1]);

    // A name a clip has, and a file that can't be read, keep what is there.
    try fixture.refused(.{ .entity = fixture.model, .save_as = "Idle" }, "is a clip of assets/climber.glb already");
    try fixture.refused(.{ .entity = fixture.model, .bones_json = "{\"Head\": [0, 0, 5]}", .save_as = &long }, "1 to 63 letters");
    try fixture.session.project.writeFile("assets/climber.glb.poses.json", "{\"poses\": {\"Nod\": {\"Head\": \"down\"}}}");
    try fixture.refused(.{ .entity = fixture.model, .bones_json = "{\"Head\": [0, 0, 5]}", .save_as = "Third" }, "correct it first");
    // Nor is what a newer zigame wrote there lost.
    try fixture.session.project.writeFile("assets/climber.glb.poses.json", "{\"mood\": 1, \"poses\": {\"Nod\": {\"Head\": [20, 0, 0]}}}");
    try fixture.refused(.{ .entity = fixture.model, .bones_json = "{\"Head\": [0, 0, 5]}", .save_as = "Third" }, "has mood, which this zigame doesn't know and writing the file would lose");
}

test "a bone with a longer name than can be kept is said to the agent and to a script, and nothing turns" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    const project = &fixture.session.project;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const long: [72]u8 = @splat('h');
    var bones = bones_fixture.person;
    bones[2].name = &long;
    try project.writeFile("assets/person.glb", try bones_fixture.glb(arena, &bones, &.{}));
    try project.writeFile("scripts/nods.lua", try std.fmt.allocPrint(arena,
        \\function on_update(self, dt)
        \\  local ok, why = pcall(zigame.animation.turn_bone, zigame.world.find("Person"), "{s}", {{ x = 0, y = 9, z = 0 }})
        \\  assert(not ok and string.find(why, "longer than 63 letters", 1, true), tostring(why))
        \\  self.state.said = (self.state.said or 0) + 1
        \\end
    , .{long}));
    const ops = fixture.session.ops();
    const person = try ops.spawn(.{ .name = "Person", .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"assets/person.glb\"},\"Script\":{\"path\":\"scripts/nods.lua\"}}" });
    try fixture.refused(.{ .entity = person, .bones_json = "{\"" ++ long ++ "\": [0, 30, 0]}" }, "longer than 63 letters");
    try ops.setPlayState(.playing);
    // More often than there are rows.
    for (0..40) |_| fixture.session.tick(1.0 / 60.0);
    for (fixture.session.script_errors.items) |script_error| std.debug.print("\n{s}\n", .{script_error.message});
    try expectEqual(@as(usize, 0), fixture.session.script_errors.items.len);
    try expect(fixture.session.world.getComponent(person, components.PosedBones) == null);
}

test "pose_bones hands a limb from IK to its bones and back while the game runs" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    const ops = fixture.session.ops();
    fixture.session.world.getComponentMut(fixture.model, components.LimbIk).?.limbs[0].reachFor(.{ 0.4, 1.7, 0.35, 0 }, .{ 0, 0, 0, 0 });
    try ops.setPlayState(.playing);
    for (0..40) |_| fixture.session.tick(1.0 / 60.0);
    const limb = &fixture.session.world.getComponentMut(fixture.model, components.LimbIk).?.limbs[0];
    const held = limb.contact;

    var bones = try fixture.pose(.{ .entity = fixture.model, .limb = "Left", .to = .fk });
    defer bones.deinit();
    try expect(bones.ok and bones.turned.len == 3 and limb.mode == .free);
    for (0..30) |_| fixture.session.tick(1.0 / 60.0);

    // By its end bone, or its number, too; with the limb's own `fade`.
    var led = try fixture.pose(.{ .entity = fixture.model, .limb = "LeftHand", .to = .ik });
    defer led.deinit();
    try expect(led.ok and limb.mode == .reach and led.turned.len == 3 and led.turned[0].leaves);
    try near(0.2, led.turned[0].left);
    for (0..30) |_| fixture.session.tick(1.0 / 60.0);
    try expectEqual(@as(usize, 0), fixture.rows().len);
    for (@as([4]f32, held), @as([4]f32, limb.contact)) |was, is| try std.testing.expectApproxEqAbs(was, is, 1e-3);

    // A turn with an ease is on its way, and there once it has passed.
    var eased = try fixture.pose(.{ .entity = fixture.model, .bones_json = "{\"Head\": [0, 30, 0]}", .ease = 0.5 });
    defer eased.deinit();
    try near(0.5, eased.turned[0].left);
    try near(0, standing(&eased, "Head").?.turn[1]);
    for (0..31) |_| fixture.session.tick(1.0 / 60.0);
    var there = try fixture.pose(.{ .entity = fixture.model });
    defer there.deinit();
    try near(30, standing(&there, "Head").?.turn[1]);

    var third = try fixture.pose(.{ .entity = fixture.model, .limb = "1", .to = .fk });
    defer third.deinit();
    try expect(third.ok and third.turned.len == 4);

    // Stop puts the character back as it was written.
    try ops.setPlayState(.stopped);
    try expectEqual(@as(usize, 0), fixture.rows().len);
    // Stopped, nothing moves on, so a turn is there at once.
    var stopped = try fixture.pose(.{ .entity = fixture.model, .bones_json = "{\"Head\": [0, 30, 0]}", .ease = 0.5 });
    defer stopped.deinit();
    try near(30, standing(&stopped, "Head").?.turn[1]);
}

test "bones the agent turns while the game plays are turned once it is stopped, and a person's are not" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    const session = fixture.session;
    const agent = session.agentOps();
    try agent.setPlayState(.playing);
    for (0..10) |_| _ = session.advance(1.0 / 60.0);
    var report = try agent.poseBones(allocator, .{ .entity = fixture.hero, .bones_json = "{\"Head\": [0, 30, 0]}", .ease = 0.5 });
    defer report.deinit();
    try expect(report.ok and report.changed);
    var own = try session.ops().poseBones(allocator, .{ .entity = fixture.hero, .bones_json = "{\"Spine\": [10, 0, 0]}" });
    defer own.deinit();
    try expect(own.ok);
    try expectEqual(@as(usize, 2), fixture.rows().len);
    try agent.setPlayState(.stopped);
    try expectEqual(@as(usize, 1), fixture.rows().len);
    try expectEqualStrings("Head", fixture.rows()[0].getBone());
    // It is there, not on its way: nothing moves on while the game is stopped.
    try expectEqual(@as(f32, 0), fixture.rows()[0].left);
    var stands = try fixture.pose(.{ .entity = fixture.hero });
    defer stands.deinit();
    try near(30, standing(&stands, "Head").?.turn[1]);

    // A limb that goes over to its bones goes over in the scene too, and what
    // was refused is refused in both.
    try agent.setPlayState(.playing);
    var over = try agent.poseBones(allocator, .{ .entity = fixture.hero, .limb = "Left", .to = .fk });
    defer over.deinit();
    try expect(over.ok);
    var refused = try agent.poseBones(allocator, .{ .entity = fixture.hero, .bones_json = "{\"Head\": null, \"Nobody\": [0, 0, 5]}" });
    defer refused.deinit();
    try expect(!refused.ok);
    try agent.setPlayState(.stopped);
    try expect(fixture.rows().len > 2);
    try expectEqualStrings("Head", fixture.rows()[0].getBone());
    try expect(session.world.getComponent(fixture.model, components.LimbIk).?.limbs[0].mode == .free);
}

test "pose_bones says in words what it can't do, and changes nothing then" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    const model = fixture.model;
    var first = try fixture.pose(.{ .entity = model, .bones_json = "{\"Head\": [0, 10, 0]}" });
    defer first.deinit();
    try fixture.refused(.{ .entity = 999 }, "there is no entity 999");
    const box = try fixture.session.ops().spawn(.{ .name = "Box", .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\"}}" });
    try fixture.refused(.{ .entity = box }, "draws no skinned model");
    // The first bone is right, and isn't turned either.
    try fixture.refused(.{ .entity = model, .bones_json = "{\"Head\": [0, 50, 0], \"head\": [0, 1, 0]}" }, "has no bone \"head\" (did you mean \"Head\"?)");
    try fixture.refused(.{ .entity = model, .bones_json = "{\"Head\": [0, 50, 0], \"Tail\": [0, 1, 0]}" }, "has no bone \"Tail\"");
    try fixture.refused(.{ .entity = model, .bones_json = "[0, 1, 0]" }, "bones is {\"Head\": [0, 20, 0]}");
    try fixture.refused(.{ .entity = model, .bones_json = "{\"Head\"" }, "bones is {\"Head\": [0, 20, 0]}");
    try fixture.refused(.{ .entity = model, .bones_json = "{\"Head\": [0, 1]}" }, "\"Head\": a turn is three numbers");
    try fixture.refused(.{ .entity = model, .bones_json = "{\"Head\": [0, 1e30, 0]}" }, "\"Head\": a turn is three numbers");
    try fixture.refused(.{ .entity = model, .bones_json = "{\"Head\": {\"angle\": 3}}" }, "and no \"angle\"");
    try fixture.refused(.{ .entity = model, .bones_json = "{\"Head\": {\"mode\": \"under\"}}" }, "\"mode\" is \"over\"");
    try fixture.refused(.{ .entity = model, .bones_json = "{\"Head\": {\"weight\": 2}}" }, "\"weight\" is 0 (the clip) to 1");
    try fixture.refused(.{ .entity = model, .bones_json = "{\"Head\": true}" }, "\"Head\": bones is");
    try fixture.refused(.{ .entity = model, .limb = "Right", .to = .fk }, "no limb \"Right\" (it has: Left)");
    try fixture.refused(.{ .entity = model, .limb = "2", .to = .fk }, "no limb \"2\"");
    try fixture.refused(.{ .entity = model, .ease = -1 }, "ease is seconds, 0 to 60");
    try fixture.refused(.{ .entity = model, .ease = 1, .save_as = "Look" }, "turn the bones first, keep the pose after");
    // Turned first and then no limb to hand over: the bones go back too.
    try fixture.refused(.{ .entity = model, .release_all = true, .limb = "Right" }, "no limb \"Right\"");
    fixture.session.world.getComponentMut(model, components.LimbIk).?.enabled = false;
    try fixture.refused(.{ .entity = model, .limb = "Left", .to = .ik }, "switched off");
    try expectEqual(@as(f32, 10), fixture.rows()[0].turn[1]);
}

test "a script turns bones, hands a limb over and lets both go, and its mistakes are named" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    try fixture.session.project.writeFile("scripts/director.lua",
        \\local frames = 0
        \\local function refused(words, ...)
        \\  local ok, why = pcall(...)
        \\  assert(not ok and string.find(why, words, 1, true), tostring(why))
        \\end
        \\function on_update(self, dt)
        \\  frames = frames + 1
        \\  local play = zigame.animation
        \\  local model = zigame.world.find("Model")
        \\  if frames == 1 then
        \\    play.turn_bone(model, "Head", { x = 0, y = 40, z = 0 }, { ease = 0.5 })
        \\    play.turn_bone(model, "Spine", { x = 12, y = 0, z = 0 }, { mode = "add", weight = 0.5, move = { x = 0, y = 0.1, z = 0 } })
        \\    play.reach(model, "Left", { x = 0.4, y = 1.7, z = 0.35 })
        \\  end
        \\  -- Said every frame it goes on, it doesn't start over.
        \\  if frames > 1 and frames <= 40 then play.turn_bone(model, "Head", { x = 0, y = 40, z = 0 }, { ease = 0.5 }) end
        \\  if frames == 40 then
        \\    local rows = model:get("PosedBones").bones
        \\    assert(#rows == 2 and rows[1].bone == "Head" and rows[1].left == 0 and rows[2].mode == "add")
        \\    play.match_limb(model, "Left", "fk")
        \\    assert(play.limb(model, "Left").mode == "free" and #model:get("PosedBones").bones == 5)
        \\    assert(play.release_bone(model, "Head", 0.2) and not play.release_bone(model, "Head"))
        \\  end
        \\  if frames == 60 then
        \\    play.match_limb(model, "Left", "ik", 0.1)
        \\    assert(play.limb(model, "Left").mode == "reach")
        \\  end
        \\  if frames == 80 then
        \\    assert(#model:get("PosedBones").bones == 1, #model:get("PosedBones").bones)
        \\    assert(play.release_bone(model) and #model:get("PosedBones").bones == 0 and not play.release_bone(model))
        \\    refused('no bone called "Haed" (did you mean "Head"?)', play.turn_bone, model, "Haed", { x = 0, y = 1, z = 0 })
        \\    refused("draws no model file with bones", play.turn_bone, self, "Head", { x = 0, y = 1, z = 0 })
        \\    refused("expected degrees like", play.turn_bone, model, "Head", 20)
        \\    refused('and no "speed"', play.turn_bone, model, "Head", { x = 0, y = 1, z = 0 }, { speed = 1 })
        \\    refused('mode is "over"', play.turn_bone, model, "Head", { x = 0, y = 1, z = 0 }, { mode = "under" })
        \\    refused("ease is seconds", play.turn_bone, model, "Head", { x = 0, y = 1, z = 0 }, { ease = -1 })
        \\    refused("every number must be finite", play.turn_bone, model, "Head", { x = 0, y = 0/0, z = 0 })
        \\    refused("has no such limb (it has: Left)", play.match_limb, model, "Right", "fk")
        \\    refused("its end held where it is", play.match_limb, model, "Left", "both")
        \\    model:set("PosedBones", { bones = { { bone = "Head", turn = { x = 0, y = 10, z = 0 } } } })
        \\    assert(#model:get("PosedBones").bones == 1 and play.release_bone(model, "Head"), "the rows, written whole")
        \\    self.state.done = true
        \\  end
        \\end
    );
    const ops = fixture.session.ops();
    _ = try ops.spawn(.{ .name = "Director", .components_json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/director.lua\"}}" });
    try ops.setPlayState(.playing);
    for (0..90) |_| fixture.session.tick(1.0 / 60.0);
    for (fixture.session.script_errors.items) |script_error| std.debug.print("\n{s}\n", .{script_error.message});
    try expectEqual(@as(usize, 0), fixture.session.script_errors.items.len);
    try expectEqual(@as(usize, 0), fixture.rows().len);
}
