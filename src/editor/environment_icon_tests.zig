//! **The Environment's row in the tree wears a sky**, not the dashed square
//! every entity with no known component gets.
//! The rule (`scene_tree.Stores.icon`) with no GPU, and the glyph a
//! real frame draws at 100 % and 175 %, read out of the UI dump — a dvui icon
//! carries its name as its accessibility label, and the dump prints it.
//!
//! Written against the tree that had no environment glyph: the rule answered
//! `empty` and the frame drew `tree_kind_empty` on the Environment's row.
//! Compared by NAME so that run compiled.
const std = @import("std");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const scene_tree = @import("scene_tree.zig");
const context_mod = @import("context.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "the rule: an Environment reads as the sky, and a camera or a light that holds one stays what it is" {
    var world = World.init(allocator);
    defer world.deinit();
    const sky = try world.createNamedEntity("Environment");
    try world.setComponent(sky, components.Environment, .{});
    try expectEqualStrings("environment", @tagName(scene_tree.iconFor(&world, sky)));

    // What an entity IS beats what it holds: a camera or a sun carrying the
    // scene's Environment still reads as the camera or the sun.
    const camera = try world.createNamedEntity("Camera");
    try world.setComponent(camera, components.CameraComponent, .{});
    try world.setComponent(camera, components.Environment, .{});
    try expectEqualStrings("camera", @tagName(scene_tree.iconFor(&world, camera)));
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, .{});
    try world.setComponent(sun, components.LightComponent, .{});
    try world.setComponent(sun, components.Environment, .{});
    try expectEqualStrings("light", @tagName(scene_tree.iconFor(&world, sun)));
}

/// The sandbox (which has an Environment entity), a session and the drawer.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    drawer: inspect_drawer.InspectDrawer = .{},
    ctx: context_mod.Context,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .ctx = .{
                .window = undefined,
                .now = 1,
                .dt = 1.0 / 60.0,
                .settle_pass = true,
                .text_input_active = false,
                .fps = 60,
                .frame_ms = 16,
            },
        };
    }

    fn deinit(self: *Fixture) void {
        self.drawer.deinit(allocator);
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

const Body = struct {
    fixture: *Fixture,

    pub fn draw(self: *Body) void {
        var area = dvui.overlay(@src(), .{ .expand = .both });
        const viewport = dvui.windowRectScale().rectFromPhysical(area.data().contentRectScale().r);
        self.fixture.drawer.draw(&self.fixture.ctx, self.fixture.session, viewport, .{ .backdrop = null });
        area.deinit();
        _ = self.fixture.drawer.takeEdit();
    }
};

fn count(haystack: []const u8, needle: []const u8) usize {
    var found: usize = 0;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, from, needle)) |at| {
        found += 1;
        from = at + needle.len;
    }
    return found;
}

test "the Environment's tree row draws the sky glyph, at 100 % and 175 %, and lints clean" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const width: u32 = @intFromFloat(420 * scale);
        const height: u32 = @intFromFloat(900 * scale);
        var harness = try harness_mod.openShared(allocator, width, height);
        defer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        var fixture = try Fixture.init();
        defer fixture.deinit();
        fixture.drawer.state.open = true;
        fixture.drawer.reveal = 1;
        var body = Body{ .fixture = &fixture };
        try harness.settle(&body, 12);

        var dump: std.Io.Writer.Allocating = .init(allocator);
        defer dump.deinit();
        try harness.dumpUi(&body, &dump.writer, .tree);
        const text = dump.written();
        // The sandbox's eight rows: one Environment, and nothing in it is an
        // untyped entity any more.
        try expectEqual(@as(usize, 1), count(text, "\"tree_kind_environment\""));
        try expectEqual(@as(usize, 0), count(text, "\"tree_kind_empty\""));
        // The other kinds are where they were (Camera, Sun, the meshes, HUD).
        try expectEqual(@as(usize, 1), count(text, "\"tree_kind_camera\""));
        try expectEqual(@as(usize, 1), count(text, "\"tree_kind_light\""));

        var result = try harness.lintUi(&body, allocator);
        defer result.dump.deinit();
        defer result.findings.deinit();
        var ours: usize = 0;
        for (result.findings.items) |finding| {
            if (!inspect_drawer.isOwnSource(finding.src_file)) continue;
            std.debug.print("tree @{d}: {s}:{d}: {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            ours += 1;
        }
        try expectEqual(@as(usize, 0), ours);
    }
}
