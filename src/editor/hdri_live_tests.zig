//! **An agent's HDRI sky, set while the preview draws, never takes the editor
//! down** (docs/RENDERING.md → "Environment", "GPU errors").
//!
//! The agent's call, as it was made: `set_environment` with an HDRI it had
//! just imported and high shadows, then `aim` and a `Light` edit (two
//! cascades, soft shadows), then a `PostProcess` edit (SSAO, SSR, bloom) and
//! a `Material` one, then a screenshot — each through `Session.ops()`, with the
//! real preview pane drawing the world between them on a renderer that loads
//! in the background, as the editor's does. The sky's maps are built on a
//! worker; the test holds the file's read with a gate and lands them on the
//! frame it chooses, every frame inside an error scope.
const std = @import("std");
const ds = @import("dvui_ds");
const harness_mod = @import("pane_test_harness.zig");
const preview_pane_mod = @import("preview_pane.zig");
const context_mod = @import("context.zig");
const ops_mod = @import("../ops/ops.zig");
const blocking_io = @import("../util/blocking_io.zig");
const components = @import("../components/mod.zig");
const fixtures = @import("../assets/fixtures.zig");
const decode = @import("../assets/decode.zig");
const compute = @import("../gpu/compute.zig");
const gpu_errors = @import("../gpu/gpu_errors.zig");
const api = @import("../ops/api.zig");
const Patience = @import("../harness/patience.zig").Patience;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A disk whose every read waits until the test opens it, however long that
/// takes on a busy machine: the sky's maps land on the frame the test
/// chooses. `Rig.deinit` opens it, so no read is left waiting on any path.
const Gate = struct {
    opened: std.atomic.Value(bool) = .init(false),

    fn reader(self: *Gate) decode.Reader {
        return .{ .ctx = self, .readFn = read };
    }

    fn read(ctx: ?*anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8, limit: usize) anyerror![]u8 {
        const self: *Gate = @ptrCast(@alignCast(ctx.?));
        var patience: Patience = .start(io, "the test to open the sky's file");
        while (!self.opened.load(.acquire)) {
            _ = patience.due();
            std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        }
        return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(limit));
    }
};

/// A sandbox with a 1024 × 512 run-length panorama imported, its preview
/// pane on the harness, and the preview's renderer loading in the
/// background through the gate.
const Rig = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    /// On the heap: half a megabyte (docs/TESTING.md → "The stack a call takes").
    preview: *preview_pane_mod.PreviewPane,
    ctx: context_mod.Context,
    harness: *Harness,
    gate: *Gate,

    fn init(harness: *Harness, gate: *Gate) !Rig {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "Pool", .{ .git = false });
        project.deinit();
        const bytes = try fixtures.skyHdr(allocator, 1024);
        defer allocator.free(bytes);
        const sky_path = try std.fs.path.join(allocator, &.{ root, "assets", "skies", "summer.hdr" });
        defer allocator.free(sky_path);
        try std.Io.Dir.cwd().createDirPath(blocking_io.io(), std.fs.path.dirname(sky_path).?);
        try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = sky_path, .data = bytes });

        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const preview = try allocator.create(preview_pane_mod.PreviewPane);
        preview.initInPlace(
            allocator,
            harness.device.device,
            harness.device.queue,
            harness.device.instance,
            &harness.overlay.renderer,
            session,
        );
        var rig: Rig = .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .preview = preview,
            .ctx = .{
                .window = undefined,
                .now = 1.0,
                .dt = Session.fixed_dt,
                .settle_pass = true,
                .text_input_active = false,
                .fps = 60,
                .frame_ms = 16,
            },
            .harness = harness,
            .gate = gate,
        };
        // The editor's preview: everything loads in the background.
        rig.preview.scene.renderer.assets.reader = gate.reader();
        rig.preview.scene.renderer.setAssetLoading(.background);
        return rig;
    }

    fn deinit(self: *Rig) void {
        self.gate.opened.store(true, .release);
        self.session.setRenderer(null);
        self.preview.deinit();
        allocator.destroy(self.preview);
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    pub fn draw(self: *Rig) void {
        var root = ds.windowFrame(@src()).focused(true).draw();
        self.preview.draw(&self.ctx);
        root.deinit();
    }

    /// One editor frame: the UI pass, one fixed step, then the preview's
    /// render into its texture — the order `runEditorWith` keeps.
    fn frame(self: *Rig) !void {
        try self.harness.open();
        self.draw();
        try self.harness.close();
        self.session.tick(Session.fixed_dt);
        self.ctx.now += Session.fixed_dt;
        try self.preview.renderScene(&self.ctx);
    }

    fn frames(self: *Rig, count: usize) !void {
        for (0..count) |_| try self.frame();
    }

    fn maps(self: *Rig) *@import("../gpu/environment_maps.zig").EnvironmentMaps {
        return &self.preview.scene.renderer.environment_maps;
    }

    fn first(self: *Rig, comptime T: type) !api.Entity {
        const found = self.session.world.entitiesWith(T);
        if (found.len == 0) return error.NotInTemplate;
        return found[0];
    }
};

/// Where the sky's build lands relative to the agent's calls.
const Landing = enum {
    /// On the frame after the `Light` edit: its second cascade rebuilds the
    /// sun's shadow map on the very frame the maps arrive.
    with_light,
    /// On the frame after the `PostProcess` edit.
    with_post,
    /// When the worker is done, whatever frame that is (the editor's timing).
    free,
};

fn agentScript(landing: Landing) !void {
    var harness = try harness_mod.openShared(allocator, 1280, 800);
    defer harness.deinit();
    harness.drawn = true;
    var gate: Gate = .{};
    if (landing == .free) gate.opened.store(true, .release);
    var rig = try Rig.init(&harness, &gate);
    defer rig.deinit();
    rig.session.setRenderer(rig.preview.scene.sessionRenderer());
    const ops = rig.session.ops();

    // The scene before: a gradient sky at medium shadows, a one-cascade sun,
    // a camera with bloom and FXAA.
    try ops.setEnvironment("{\"environment\":{\"sky\":\"gradient\",\"shadow_quality\":\"medium\"}}");
    const sun = try rig.first(components.LightComponent);
    try ops.setComponent(.{ .entity = sun, .component = "Light", .fields_json = "{\"cast_shadows\":true,\"shadow_cascades\":1,\"shadow_softness\":0}" });
    const camera = try rig.first(components.CameraComponent);
    try ops.setComponent(.{ .entity = camera, .component = "PostProcess", .fields_json = "{\"bloom\":0.1,\"fxaa\":true,\"ssao\":0,\"ssr\":0}" });
    try rig.frames(8);

    const scope = compute.ErrorScope.push(harness.device.device, harness.device.instance);
    // Popped once, whatever happens: a scope left on the shared device would
    // swallow the next test's errors.
    var popped = false;
    defer if (!popped) {
        _ = scope.pop();
    };
    try ops.setEnvironment(
        \\{"environment":{"sky":"hdri","hdri":"assets/skies/summer.hdr","hdri_rotation":0,"ambient_intensity":0.53,"reflection_intensity":0.7,"sky_intensity":0.9,"fog":"linear","fog_color":[0.45,0.74,0.85,1],"fog_start":12.6,"fog_end":45,"shadow_quality":"high"}}
    );
    try rig.frames(2);
    _ = try ops.aim(.{ .entity = sun, .at = .{ 5.6, 0, -3.8 } });
    try rig.frame();
    if (landing == .with_light) {
        // Still held: the sky lands on the frame the test chooses.
        try expect(rig.maps().isPending());
        gate.opened.store(true, .release);
        rig.maps().building.waitBuilt();
    }
    try ops.setComponent(.{ .entity = sun, .component = "Light", .fields_json = "{\"intensity\":2.28,\"color\":[1,0.925,0.81,1],\"shadow_distance\":29,\"shadow_cascades\":2,\"shadow_softness\":1.8}" });
    try rig.frame();
    if (landing == .with_post) {
        // Still held: the sky lands on the frame the test chooses.
        try expect(rig.maps().isPending());
        gate.opened.store(true, .release);
        rig.maps().building.waitBuilt();
    }
    try ops.setComponent(.{ .entity = camera, .component = "PostProcess", .fields_json = "{\"ssao\":0.32,\"ssao_radius\":0.52,\"ssr\":0.24,\"ssr_distance\":8,\"ssr_max_roughness\":0.43,\"vignette\":0.16,\"bloom\":0.052,\"bloom_threshold\":1.35,\"saturation\":1.03,\"contrast\":1.03,\"fxaa\":true}" });
    try rig.frame();
    const mesh = try rig.first(components.MeshRenderer);
    try ops.setComponent(.{ .entity = mesh, .component = "Material", .fields_json = "{\"keep_base\":false,\"roughness\":0.2,\"specular_size\":0,\"rim_width\":0}" });
    try rig.frame();

    // Frames go on until the sky is up, then the agent's screenshot.
    var patience: Patience = .start(std.testing.io, "the sky's maps to land");
    while (rig.maps().isPending()) {
        _ = patience.due();
        std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
        try rig.frame();
    }
    try rig.frames(3);
    const top: api.ProbeRequest = .{ .height = 36, .render_width = 640, .render_height = 360 };
    _ = try ops.probePixels(top);
    popped = true;
    try expectEqual(@as(usize, 0), scope.pop());
    try expect(rig.maps().hdri_ready);
}

test "an agent's HDRI sky landing on the frame of its Light edit never errors the preview" {
    try agentScript(.with_light);
}

test "an agent's HDRI sky landing on the frame of its PostProcess edit never errors the preview" {
    try agentScript(.with_post);
}

test "an agent's HDRI sky and its lighting edits, on the editor's own timing, never error the preview" {
    try agentScript(.free);
}

test "a GPU error the preview survives is a note in its status strip" {
    var harness = try harness_mod.openShared(allocator, 1280, 800);
    defer harness.deinit();
    harness.drawn = true;
    var gate: Gate = .{};
    gate.opened.store(true, .release);
    var rig = try Rig.init(&harness, &gate);
    defer rig.deinit();
    gpu_errors.resetForTest();
    defer gpu_errors.resetForTest();
    gpu_errors.test_expects_errors = true;
    try rig.frames(2);
    try expect(rig.preview.shownNotice() == null);

    // What the device's callback does with an error no scope caught.
    gpu_errors.report("validation", "a bind group names a released view");
    try rig.frame();
    const note = rig.preview.shownNotice() orelse return error.NoNotice;
    try expect(std.mem.indexOf(u8, note, "GPU error") != null);
}
