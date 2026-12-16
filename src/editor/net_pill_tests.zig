//! **The status strip's network pill** (docs/NETWORKING.md → "The doors"):
//! shown while a match is hosted or joined on the session, absent otherwise,
//! and lint-clean beside the strip's other pills at 1.0 and 1.75.
const std = @import("std");
const ops = @import("../ops/ops.zig");
const preview_pane = @import("preview_pane.zig");
const shell = @import("shell.zig");
const ui_dump = @import("ui_dump.zig");
const harness_mod = @import("pane_test_harness.zig");
const ui_lint = @import("ui_lint.zig");
const log_buffer = @import("../ops/log_buffer.zig");
const sim_network = @import("../net/sim_network.zig");
const live_mod = @import("../net/live.zig");
const Context = @import("context.zig").Context;

const Harness = harness_mod.Harness;
const Session = ops.Session;
const PreviewPane = preview_pane.PreviewPane;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// The preview pane alone over the platformer, hosting a match nobody has
/// joined yet on a simulated wire.
const Body = struct {
    tmp: std.testing.TmpDir,
    network: *sim_network.SimNetwork,
    session: *Session,
    pane: PreviewPane,
    ctx: Context = .{ .window = undefined, .now = 1, .dt = Session.fixed_dt, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

    fn init(harness: *Harness, hosting: bool) !*Body {
        const self = try allocator.create(Body);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path);
        var project = try ops.Project.createWithOptions(allocator, path[0..length], "platformer", "Pill", .{ .git = false });
        project.deinit();
        const network = try sim_network.SimNetwork.create(allocator, 2, .{}, 1);
        errdefer network.destroy();
        const session = try Session.open(allocator, std.testing.io, path[0..length]);
        errdefer session.deinit();
        try session.loadDefaultScene();
        if (hosting) {
            session.net_live = try live_mod.Live.host(allocator, std.testing.io, session, network.transport(0), null, .{ .expected_players = 2 });
        }
        self.* = .{
            .tmp = tmp,
            .network = network,
            .session = session,
            .pane = PreviewPane.init(allocator, harness.device.device, harness.device.queue, harness.device.instance, &harness.overlay.renderer, session),
        };
        return self;
    }

    fn deinit(self: *Body) void {
        self.pane.deinit();
        // The session's leave still sends on the wire: the network goes last.
        self.session.deinit();
        self.network.destroy();
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    pub fn draw(self: *Body) void {
        self.pane.draw(&self.ctx);
        _ = self.session.advance(Session.fixed_dt);
        self.ctx.now += Session.fixed_dt;
    }
};

fn livePreviewWidth(scale: f32) f32 {
    const window = 1280 / scale;
    const inner = window - 2;
    const chat = shell.Shell.clampRatio(ui_dump.Scene.split_ratio, inner) * inner;
    return inner - chat - shell.Shell.handle_size;
}

fn checkPill(scale: f32, hosting: bool) !void {
    const width = livePreviewWidth(scale);
    const height: f32 = (720 / scale) - shell.Shell.title_bar_height - 2;
    var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(width * scale)), @intFromFloat(@round(height * scale)));
    defer harness.deinit();
    harness.scale = scale;
    harness.fixed_clock = true;
    log_buffer.clear();
    const body = try Body.init(&harness, hosting);
    defer body.deinit();
    try harness.settle(body, 6);

    var dump = try ui_dump.captureUi(allocator, &harness, body, .{ .pane = .preview, .scale = scale });
    defer dump.deinit();
    var pill: ?ui_lint.Widget = null;
    for (dump.frame.widgets) |widget| {
        if (std.mem.eql(u8, widget.tag, preview_pane.net_pill_tag)) pill = widget;
    }
    if (!hosting) {
        try expect(pill == null);
        return;
    }
    const found = pill orelse {
        std.debug.print("@{d}: no network pill in the strip while hosting\n", .{scale});
        return error.NoNetPill;
    };
    try expect(found.visible);
    // It says the match is waiting for its second player (the words are the
    // pill's label, a child of the tagged box).
    var says_waiting = false;
    for (dump.frame.widgets) |widget| {
        if (std.mem.indexOf(u8, widget.text, "net: waiting 1/2") != null) says_waiting = true;
    }
    try expect(says_waiting);
    // …and nothing in the strip is cut, outside its parent or overlapping.
    var findings = try dump.lint(allocator, .{});
    defer findings.deinit();
    var counted: usize = 0;
    for (findings.items) |finding| {
        counted += 1;
        std.debug.print("@{d}: {s}:{d} {s} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.widget, finding.message });
    }
    try std.testing.expectEqual(@as(usize, 0), counted);
}

test "the network pill shows while a match is hosted, says who it waits for, and is lint-clean at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        try checkPill(scale, true);
        try checkPill(scale, false);
    }
}

/// A client of a state-sync match: the preview's session joined a host that
/// runs in a second session on the same simulated wire.
const SyncBody = struct {
    tmp: std.testing.TmpDir,
    network: *sim_network.SimNetwork,
    host: *Session,
    session: *Session,
    pane: PreviewPane,
    ctx: Context = .{ .window = undefined, .now = 1, .dt = Session.fixed_dt, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

    fn init(harness: *Harness) !*SyncBody {
        const self = try allocator.create(SyncBody);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path);
        var project = try ops.Project.createWithOptions(allocator, path[0..length], "platformer", "Pill", .{ .git = false });
        project.deinit();
        const network = try sim_network.SimNetwork.create(allocator, 2, .{}, 1);
        errdefer network.destroy();
        const host = try Session.open(allocator, std.testing.io, path[0..length]);
        errdefer host.deinit();
        try host.loadDefaultScene();
        const session = try Session.open(allocator, std.testing.io, path[0..length]);
        errdefer session.deinit();
        try session.loadDefaultScene();
        host.net_live = try live_mod.Live.host(allocator, std.testing.io, host, network.transport(0), null, .{ .model = .state_sync, .expected_players = 2 });
        session.net_live = try live_mod.Live.join(allocator, std.testing.io, session, network.transport(1), null, .{ .hub = 0 }, .{ .model = .state_sync });
        try host.ops().setPlayState(.playing);
        try session.ops().setPlayState(.playing);
        self.* = .{
            .tmp = tmp,
            .network = network,
            .host = host,
            .session = session,
            .pane = PreviewPane.init(allocator, harness.device.device, harness.device.queue, harness.device.instance, &harness.overlay.renderer, session),
        };
        return self;
    }

    fn deinit(self: *SyncBody) void {
        self.pane.deinit();
        self.session.deinit();
        self.host.deinit();
        self.network.destroy();
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    pub fn draw(self: *SyncBody) void {
        self.pane.draw(&self.ctx);
        _ = self.host.advance(Session.fixed_dt);
        _ = self.session.advance(Session.fixed_dt);
        self.network.advance(17);
        self.ctx.now += Session.fixed_dt;
    }
};

test "a state-sync client's pill says its largest correction, lint-clean at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const width = livePreviewWidth(scale);
        const height: f32 = (720 / scale) - shell.Shell.title_bar_height - 2;
        var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(width * scale)), @intFromFloat(@round(height * scale)));
        defer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        log_buffer.clear();
        const body = try SyncBody.init(&harness);
        defer body.deinit();
        try harness.settle(body, 40);
        try expect(body.session.net_live.?.isRunning());

        var dump = try ui_dump.captureUi(allocator, &harness, body, .{ .pane = .preview, .scale = scale });
        defer dump.deinit();
        var says_cm = false;
        for (dump.frame.widgets) |widget| {
            if (std.mem.startsWith(u8, widget.text, "net: 2/2") and std.mem.endsWith(u8, widget.text, " cm")) says_cm = true;
        }
        if (!says_cm) {
            for (dump.frame.widgets) |widget| {
                if (std.mem.startsWith(u8, widget.text, "net")) std.debug.print("@{d}: the pill says \"{s}\"\n", .{ scale, widget.text });
            }
        }
        try expect(says_cm);
        var findings = try dump.lint(allocator, .{});
        defer findings.deinit();
        for (findings.items) |finding| std.debug.print("@{d}: {s}:{d} {s} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.widget, finding.message });
        try std.testing.expectEqual(@as(usize, 0), findings.items.len);
    }
}
