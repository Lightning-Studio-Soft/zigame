//! A screen in a match (docs/UI.md -> "Values"): what one player's widget changes is the same on
//! every machine, or it changes nothing.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const sim_harness = @import("sim_harness.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Driver = @import("driver.zig").Driver;
const allocator = std.testing.allocator;

const panel_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Panel","components":{"Screen":{"layer":"window","pauses_world":false,"captures_input":false,"interactive":"pointer"}}},
    \\{"id":1,"name":"Ready","parent":0,"components":{"Toggle":{"label":"Ready","bind":"ready","anchor":"top_left","pivot":"top_left","offset":[100,100],"size":[300,60],"width_mode":"pixels","height_mode":"pixels"}}},
    \\{"id":2,"name":"Buy","parent":0,"components":{"Button":{"label":"Buy","anchor":"top_left","pivot":"top_left","offset":[100,300],"size":[300,60],"reactions":[{"on":"click","do":"add_to_variable","target":"bought","value":"1"}]}}}]}
;

const Click = enum { nothing, toggle, button };

/// Player 2 opens the panel and presses a widget of it once, a second into the match.
const Hand = struct {
    presses: Click,
    ready: [2]i8 = @splat(-1),
    bought: [2]f64 = @splat(-1),
    was_up: bool = false,
    ever: [2]f64 = @splat(0),

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, _: *Driver) void {
        const self: *Hand = @ptrCast(@alignCast(ctx));
        if (slot < 1 or slot > 2) return;
        session.ui_width = 1920;
        session.ui_height = 1080;
        if (slot == 2 and tick >= 30 and !self.was_up) {
            self.was_up = true;
            session.ops().showScreen(.{ .name = "panel" }) catch |err| std.debug.print("not shown: {s}\n", .{@errorName(err)});
        }
        if (slot == 2 and tick >= 60) {
            const y: f32 = switch (self.presses) {
                .nothing => 0,
                .toggle => 130,
                .button => 330,
            };
            if (y != 0) session.ops().injectInput(.{ .kind = .mouse_button, .name = "left", .phase = .press, .frames = 2, .x = 200, .y = y }) catch {};
            self.presses = .nothing;
        }
        // Where a real match reads this machine's keys (`live.zig`), and a screen its pointer.
        _ = session.captureInputFrame(1);
        self.ready[slot - 1] = if (flagOf(session)) 1 else 0;
        const bought = components.variables_mod.getNumber(&session.world, "bought") orelse -1;
        self.bought[slot - 1] = bought;
        self.ever[slot - 1] = @max(self.ever[slot - 1], bought + @as(f64, @floatFromInt(self.ready[slot - 1])));
    }
};

fn flagOf(session: *Session) bool {
    const table = components.variables_mod.tableConst(&session.world) orelse return false;
    return (table.get("ready") orelse return false).flag;
}

/// How a match went: whether the worlds were still the same, and whether any had the change.
const Went = struct { in_sync: bool, changed: bool };

fn play(model: sim_harness.Model, presses: Click, engine: ?[]const u8) !Went {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "match" });
    defer allocator.free(root);
    {
        var project = try Project.createWithOptions(allocator, root, "empty", "Match", .{ .git = false });
        defer project.deinit();
        try project.writeFile("ui/panel.json", panel_json);
        if (engine) |version| try project.setManifestKey(allocator, "engine", version);
        const session = try Session.open(allocator, std.testing.io, root);
        defer session.deinit();
        try session.loadDefaultScene();
        _ = try session.ops().spawn(.{
            .name = "Counts",
            .components_json = "{\"Variables\":{\"vars\":[{\"name\":\"ready\",\"kind\":\"flag\"},{\"name\":\"bought\"}]},\"Replicated\":{\"fields\":\"Variables\"}}",
        });
        try session.ops().saveScene("scenes/main.json");
    }
    var hand = Hand{ .presses = presses };
    var report = try sim_harness.run(allocator, std.testing.io, root, .{
        .model = model,
        .ticks = 600,
        .input_rate = 0.2,
        .seed = 7,
        .conditions = .{ .latency_ms = 40, .jitter_ms = 5 },
        .watch = .{ .ctx = &hand, .call = Hand.watch },
    });
    defer report.deinit(allocator);
    try std.testing.expect(report.refusal == null);
    // What one machine shows the other has too, unless the two went apart.
    if (report.in_sync) {
        try std.testing.expectEqual(hand.ready[0], hand.ready[1]);
        try std.testing.expectEqual(hand.bought[0], hand.bought[1]);
    }
    return .{ .in_sync = report.in_sync, .changed = hand.ever[0] + hand.ever[1] > 0 };
}

const Case = struct { sim_harness.Model, Click };
const alike = Went{ .in_sync = true, .changed = false };

test "net.screens: a screen that is only open on one machine leaves a lockstep match in step" {
    try std.testing.expectEqual(alike, try play(.lockstep, .nothing, null));
}

test "net.screens: in lockstep and rollback a tick box and a button leave the match's values alone" {
    for ([_]Case{ .{ .lockstep, .toggle }, .{ .lockstep, .button }, .{ .rollback, .toggle }, .{ .rollback, .button } }) |case| {
        try std.testing.expectEqual(alike, try play(case[0], case[1], null));
    }
}

test "net.screens: under state sync the host's word comes over what a player's screen changed" {
    for ([_]Click{ .toggle, .button }) |click| {
        try std.testing.expectEqual(Went{ .in_sync = true, .changed = true }, try play(.state_sync, click, null));
    }
}

test "net.screens: a button of a game made with 1.0 changes its player's world alone, as it did" {
    try std.testing.expectEqual(Went{ .in_sync = false, .changed = true }, try play(.lockstep, .button, "\"1.0.0\""));
    // What is new has no old way.
    try std.testing.expectEqual(alike, try play(.lockstep, .toggle, "\"1.0.0\""));
}
