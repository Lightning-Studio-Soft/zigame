//! **200 actions over the network** (docs/NETWORKING.md -> "Input frames"):
//! a map past an ordinary
//! game's 64 digital and 8 axis actions plays over lockstep, rollback and
//! state sync, and an action past the first 64 pressed on one machine is
//! pressed in the same tick on the others — the game's own script counts
//! each player's presses of them, and every peer's world agrees.
const std = @import("std");
const sim_harness = @import("sim_harness.zig");
const components = @import("../components/mod.zig");
const ops_mod = @import("../ops/ops.zig");
const Driver = @import("driver.zig").Driver;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// Digital actions `act0` … on keys `Key 0` …, and axis actions `axis0` …:
/// 200 in all.
const digital_count = 190;
const axis_count = 10;

fn manifest() ![]u8 {
    var text: std.Io.Writer.Allocating = .init(allocator);
    errdefer text.deinit();
    try text.writer.writeAll("{\"name\":\"ManyNet\",\"engine\":\"0.1.0\",\"default_scene\":\"scenes/main.json\",\"input\":{");
    for (0..digital_count) |index| {
        try text.writer.print("\"act{d}\":{{\"keys\":[\"Key {d}\"]}},", .{ index, index });
    }
    for (0..axis_count) |index| {
        if (index > 0) try text.writer.writeByte(',');
        try text.writer.print("\"axis{d}\":{{\"kind\":\"axis\",\"keys\":[\"Axis {d}\"]}}", .{ index, index });
    }
    try text.writer.writeAll("}}");
    return text.toOwnedSlice();
}

/// Each player's presses of the actions past the first 64, and moves of the
/// axis actions past the first 8, counted by the game itself.
const counting_script =
    \\function on_update(self, dt)
    \\  for p = 1, 2 do
    \\    local input = zigame.input.player(p)
    \\    for i = 64, 189 do
    \\      if input.pressed("act" .. i) then zigame.vars.add("high" .. p, 1) end
    \\    end
    \\    for i = 8, 9 do
    \\      if input.axis("axis" .. i) ~= 0 then zigame.vars.add("axes" .. p, 1) end
    \\    end
    \\  end
    \\end
;

const Made = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn deinit(self: *Made) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

fn makeProject() !Made {
    var tmp = std.testing.tmpDir(.{});
    errdefer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "manynet" });
    errdefer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "ManyNet", .{ .git = false });
    defer project.deinit();
    const text = try manifest();
    defer allocator.free(text);
    try project.writeFile("project.json", text);
    try project.writeFile("scripts/count.lua", counting_script);
    const session = try Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    const ops = session.ops();
    _ = try ops.spawn(.{
        .name = "Counts",
        .components_json = "{\"Variables\":{\"vars\":[{\"name\":\"high1\"},{\"name\":\"high2\"},{\"name\":\"axes1\"},{\"name\":\"axes2\"}]}}",
    });
    _ = try ops.spawn(.{ .name = "Counter", .components_json = "{\"Script\":{\"path\":\"scripts/count.lua\"}}" });
    try ops.saveScene("scenes/main.json");
    return .{ .tmp = tmp, .root = root };
}

/// What each peer's game counted, last seen (index: its slot - 1).
const Counts = struct {
    high: [2][2]f64 = @splat(@splat(-1)),
    axes: [2][2]f64 = @splat(@splat(-1)),

    fn watch(ctx: *anyopaque, slot: u8, _: u64, session: *Session, _: *Driver) void {
        const self: *Counts = @ptrCast(@alignCast(ctx));
        if (slot < 1 or slot > 2) return;
        for (0..2) |player| {
            var name: [8]u8 = undefined;
            const high = std.fmt.bufPrint(&name, "high{d}", .{player + 1}) catch return;
            self.high[slot - 1][player] = components.variables_mod.getNumber(&session.world, high) orelse return;
            const axes = std.fmt.bufPrint(&name, "axes{d}", .{player + 1}) catch return;
            self.axes[slot - 1][player] = components.variables_mod.getNumber(&session.world, axes) orelse return;
        }
    }
};

fn play(model: sim_harness.Model) !void {
    var made = try makeProject();
    defer made.deinit();
    var counts: Counts = .{};
    var report = try sim_harness.run(allocator, std.testing.io, made.root, .{
        .model = model,
        .peers = 2,
        .ticks = 900,
        .input_rate = 0.5,
        .seed = 200,
        .conditions = .{ .latency_ms = 40, .jitter_ms = 5 },
        .verify_replay = model == .state_sync,
        .watch = .{ .ctx = &counts, .call = Counts.watch },
    });
    defer report.deinit(allocator);
    std.debug.print("{s}: high presses {any}, axis moves {any}\n", .{ @tagName(model), counts.high, counts.axes });
    try expect(report.refusal == null);
    try expect(report.in_sync);
    if (model == .state_sync) {
        // The host runs both players: the client's presses reached it.
        try expect(counts.high[0][1] > 0 and counts.axes[0][1] > 0);
        try expect(report.replay_ticks_compared == report.ticks and report.replay_first_mismatch == null);
        return;
    }
    // Every peer runs every player: each counted both players' presses past
    // the first 64 (and `in_sync`: every peer's world, these counts in it,
    // agreed at every digest).
    for (counts.high, counts.axes) |high, axes| {
        for (high, axes) |presses, moves| try expect(presses > 0 and moves > 0);
    }
}

test "200 actions over lockstep: an action past the first 64 pressed on one peer presses on the other" {
    try play(.lockstep);
}

test "200 actions over rollback: an action past the first 64 pressed on one peer presses on the other" {
    try play(.rollback);
}

test "200 actions over state sync: the client's actions past the first 64 reach the host, and a replay of its frames agrees" {
    try play(.state_sync);
}
