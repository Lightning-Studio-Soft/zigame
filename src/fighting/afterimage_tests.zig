//! **Afterimage's fighters are the art pipeline's** (docs/FIGHTING.md → "Animation", docs/ASSETS.md): the example, opened as a fresh copy, dresses each `Fighter`
//! in its `.glb` — a skinned model carrying every clip its moves file names,
//! as long as the move it plays — and the fight poses that model through the
//! Session's own doors, `inject_input` and `step`.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const blocking_io = @import("../util/blocking_io.zig");
const gltf = @import("../assets/gltf.zig");
const frame_data = @import("frame_data.zig");
const animation = @import("animation.zig");
const components = @import("../components/mod.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;

/// A fresh copy of the Afterimage example in a temporary folder.
const Copy = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init() !Copy {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "afterimage" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "afterimage", "Afterimage", .{ .git = false });
        project.deinit();
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(self: *Copy) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

const Fighter = struct { name: []const u8, model: []const u8, moveset: []const u8 };
const fighters = [_]Fighter{
    .{ .name = "Rei", .model = "assets/fighters/rei.glb", .moveset = "assets/fighters/rei.moves.json" },
    .{ .name = "Kai", .model = "assets/fighters/kai.glb", .moveset = "assets/fighters/kai.moves.json" },
};

/// The entity called `name` in the session's world.
fn byName(session: *Session, name: []const u8) ?u32 {
    var entities = session.world.entityIterator();
    while (entities.next()) |entity| {
        const found = session.world.getName(entity) orelse continue;
        if (std.mem.eql(u8, found, name)) return entity;
    }
    return null;
}

/// The clip `name` of `model`, in frames at 60 a second (rounded).
fn clipFrames(model: *const gltf.Model, name: []const u8) ?u32 {
    const clip = model.findAnimation(name) orelse return null;
    return @intFromFloat(@round(clip.duration * @as(f32, @floatFromInt(animation.frames_per_second))));
}

test "Afterimage's fighters wear the pipeline's models, and every clip their moves files name is in them" {
    var copy = try Copy.init();
    defer copy.deinit();
    const session = try Session.open(allocator, blocking_io.io(), copy.root);
    defer session.deinit();
    try session.loadDefaultScene();
    for (fighters) |fighter| {
        errdefer std.debug.print("fighter {s}\n", .{fighter.name});
        // The scene dresses the fighter in its model, posed by the fight.
        const entity = byName(session, fighter.name) orelse return error.TestUnexpectedResult;
        const renderer = session.world.getComponent(entity, components.MeshRenderer) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(fighter.model, renderer.getMesh());
        const animator = session.world.getComponent(entity, components.Animator) orelse return error.TestUnexpectedResult;
        try std.testing.expect(animator.root_motion);
        try std.testing.expect(session.world.getComponent(entity, components.HitFlash) != null);
        try std.testing.expect(session.world.getComponent(entity, components.Outline) != null);
        const material = session.world.getComponent(entity, components.MaterialComponent) orelse return error.TestUnexpectedResult;
        try std.testing.expect(material.model == .toon);

        // The model: one skin, toon masks, and a clip for every state and move.
        const model_path = try std.fs.path.join(allocator, &.{ copy.root, fighter.model });
        defer allocator.free(model_path);
        var model = try gltf.loadFile(allocator, model_path, null);
        defer model.deinit();
        try std.testing.expectEqual(@as(usize, 1), model.skins.len);
        var colored = false;
        for (model.primitives) |primitive| colored = colored or primitive.colors != null;
        try std.testing.expect(colored);

        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const moveset_path = try std.fs.path.join(arena, &.{ copy.root, fighter.moveset });
        const text = try std.Io.Dir.cwd().readFileAlloc(blocking_io.io(), moveset_path, arena, .limited(1 << 20));
        var diagnostic: frame_data.Diagnostic = .{};
        const set = try frame_data.parse(arena, text, &diagnostic);
        inline for (frame_data.animation_states) |state| {
            const ref = @field(set.animation, state);
            errdefer std.debug.print("state {s}: clip \"{s}\"\n", .{ state, ref.name });
            const frames = clipFrames(&model, ref.name) orelse return error.TestUnexpectedResult;
            try std.testing.expect(ref.hold <= frames);
        }
        for (set.moves) |move| {
            errdefer std.debug.print("move {s}: clip \"{s}\"\n", .{ move.name, move.clipName() });
            const frames = clipFrames(&model, move.clipName()) orelse return error.TestUnexpectedResult;
            // Long enough for every frame the move shows (it settles on its last).
            try std.testing.expect(frames + 1 >= move.total);
        }
        // Two fighting styles: Rei on twos, Kai on threes.
        try std.testing.expect(set.animation.step >= 2);
    }
}

test "a jab in the Afterimage example poses Rei's model on the jab's frame, through inject_input and step" {
    var copy = try Copy.init();
    defer copy.deinit();
    const session = try Session.open(allocator, blocking_io.io(), copy.root);
    defer session.deinit();
    try session.loadDefaultScene();
    const ops = session.ops();
    try ops.setPlayState(.playing);
    // The round's 60-frame intro, and a frame to act on.
    try ops.step(62);
    const rei = byName(session, "Rei") orelse return error.TestUnexpectedResult;
    const idle = session.world.getComponent(rei, components.Animator) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("idle", idle.getClip());
    try ops.injectInput(.{ .kind = .action, .name = "light", .phase = .press });
    for (1..12) |_| {
        try ops.step(1);
        const state = (session.world.getComponent(rei, components.Fighter) orelse return error.TestUnexpectedResult).state;
        const animator = session.world.getComponent(rei, components.Animator) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("5L", animator.getClip());
        try std.testing.expect(!animator.playing);
        // Rei fights on twos: frame 5 of the jab (its first active one) shows clip frame 5.
        const shown = animation.stepped(state.frame, 2);
        try std.testing.expectEqual(@as(f32, @floatFromInt(shown)) / 60.0, animator.time);
    }
}
