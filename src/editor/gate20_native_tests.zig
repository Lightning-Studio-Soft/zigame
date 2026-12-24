//! **Phase 20, "Native components in Zig" — the editor's half, as a test**
//! (docs/PROJECT_FORMAT.md -> "Native code").
//!
//! `src/ops/gate20_native_tests.zig` performs the item through the ops; this
//! is what only a real frame answers, through the real chat and preview panes
//! at 100 % and 175 %: a project whose `src/` defines `Wobble` opens in the
//! editor (the session built it), the preview renders it live, the Play chip
//! pressed with a real mouse plays it — the native system moving the entity
//! between frames exactly as the editor's own loop steps it — and the inspect
//! drawer shows the component and its fields, from the registry, like any
//! built-in's, with the layout lint clean over the whole shell.
const std = @import("std");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const preview_pane = @import("preview_pane.zig");
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const gate20 = @import("../ops/gate20_native_tests.zig");
const components = @import("../components/mod.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const scales = [_]f32{ 1, 1.75 };
const window_width: u32 = 2560;
const window_height: u32 = 1440;

const Gate = struct {
    project: gate20.NativeProject,
    session: *Session,
    scene: *ui_dump.Scene,
    harness: *Harness,
    buoy: api.Entity,

    fn init(harness: *Harness) !*Gate {
        const self = try allocator.create(Gate);
        errdefer allocator.destroy(self);
        var project = try gate20.NativeProject.init();
        errdefer project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), project.root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        // Something the picture shows: a cube carrying the native component.
        const buoy = try session.ops().spawn(.{ .name = "Buoy", .components_json = "{\"Transform\":{\"position\":[0,1,0]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"orange\"},\"Wobble\":{\"amplitude\":0.75}}" });
        try session.ops().saveScene("scenes/main.json");
        self.* = .{
            .project = project,
            .session = session,
            .scene = try ui_dump.Scene.create(allocator, harness, session),
            .harness = harness,
            .buoy = buoy,
        };
        self.scene.live_preview = true;
        return self;
    }

    fn deinit(self: *Gate) void {
        self.scene.destroy();
        self.session.deinit();
        self.project.deinit();
        allocator.destroy(self);
    }

    pub fn draw(self: *Gate) void {
        self.scene.draw();
        self.scene.ctx.text_input_active = self.harness.window().textInputRequested() != null;
    }

    fn frame(self: *Gate) !void {
        try self.harness.open();
        self.draw();
        try self.harness.close();
    }

    fn settle(self: *Gate, frames: usize) !void {
        for (0..frames) |_| try self.frame();
    }

    fn hoverPicture(self: *Gate) !void {
        const rect = self.scene.preview.content_rect orelse return error.NoPicture;
        try self.harness.open();
        try self.harness.moveTo(rect.x + rect.w / 2, rect.y + rect.h / 2);
        self.draw();
        try self.harness.close();
        try self.settle(2);
    }

    fn clickTag(self: *Gate, tag: []const u8) !void {
        if (self.harness.window().tags.get(tag) == null) {
            std.debug.print("@{d}: nothing is tagged \"{s}\"\n", .{ self.harness.scale, tag });
            return error.NoSuchTag;
        }
        try self.harness.open();
        try self.harness.moveToTag(tag);
        try self.harness.press();
        self.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.release();
        self.draw();
        try self.harness.close();
    }

    fn height(self: *Gate) f32 {
        return self.session.world.getComponent(self.buoy, components.Transform).?.position[1];
    }

    fn dumpContains(self: *Gate, needle: []const u8) !bool {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try self.harness.dumpUi(self, &out.writer, .tree);
        return std.mem.indexOf(u8, out.written(), needle) != null;
    }
};

fn open(scale: f32) !struct { harness: *Harness, gate: *Gate } {
    const harness = try allocator.create(Harness);
    errdefer allocator.destroy(harness);
    harness.* = try harness_mod.openShared(allocator, window_width, window_height);
    errdefer harness.deinit();
    harness.scale = scale;
    const gate = try Gate.init(harness);
    errdefer gate.deinit();
    try gate.settle(10);
    return .{ .harness = harness, .gate = gate };
}

fn close(opened: anytype) void {
    opened.gate.deinit();
    opened.harness.deinit();
    allocator.destroy(opened.harness);
}

test "gate 20 (editor): the preview plays a project's native component with a real mouse, and the drawer shows its fields" {
    for (scales) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const gate = opened.gate;
        // The session the editor opened built src/ and registered Wobble.
        try expect(gate.session.registry.getMetaByName("Wobble") != null);
        try expect(gate.session.native.?.lib != null);

        // Play, pressed on the tool bar.
        try gate.hoverPicture();
        try gate.clickTag(preview_pane.Tool.play.tagName().?);
        try expectEqual(api.PlayState.playing, gate.session.play_state);
        const start = gate.session.frame;
        var lowest: f32 = std.math.inf(f32);
        var highest: f32 = -std.math.inf(f32);
        // One second of the editor's own loop: one fixed step a frame.
        for (0..60) |_| {
            try gate.frame();
            lowest = @min(lowest, gate.height());
            highest = @max(highest, gate.height());
        }
        try expect(gate.session.frame >= start + 60);
        // A full wobble: up and down by (nearly) the amplitude around y = 1.
        if (!(highest > 1.6 and lowest < 0.4)) {
            std.debug.print("@{d}: the buoy stayed between y = {d} and {d}\n", .{ scale, lowest, highest });
            return error.DidNotWobble;
        }
        try gate.session.ops().setPlayState(.paused);
        try gate.settle(2);

        // The drawer on the buoy: the native component, its fields by name.
        gate.scene.preview.drawer.state.selectAndOpen(gate.buoy);
        gate.scene.preview.drawer.reveal = 1;
        try gate.settle(8);
        // Its card is the last of three, under the MeshRenderer's: `End`
        // with the pointer over the panel brings it up, at either scale.
        const panel = gate.scene.preview.drawer.panelMeasure().viewport;
        try gate.harness.open();
        try gate.harness.moveTo(panel.x + panel.w * 0.15, panel.y + panel.h * 0.5);
        try gate.harness.pressKey(.end);
        gate.draw();
        try gate.harness.close();
        try gate.settle(8);
        try expect(try gate.dumpContains("Wobble"));
        try expect(try gate.dumpContains("Amplitude"));
        try expect(try gate.dumpContains("Frequency"));

        // …and the whole shell, the native rows included, lints clean.
        try gate.harness.open();
        try gate.harness.moveTo(2, 2);
        gate.draw();
        try gate.harness.close();
        try gate.settle(3);
        var lint = try gate.harness.lintUi(gate, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.findings.items) |finding| {
            std.debug.print("gate 20 @{d}: {s}:{d} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        }
        try expectEqual(@as(usize, 0), lint.findings.items.len);
    }
}
