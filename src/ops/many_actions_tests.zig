//! **A project declares as many actions as it likes** (docs/PROJECT_FORMAT.md
//! -> "Input map"). Run 8's
//! game needed 33 when the engine held 32, and 64 was only a bigger wall: here
//! a map of 200 loads whole, every action presses on its own through the
//! game's scripts, `set_input_map` takes more, and a replay presses the last
//! ones by name.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const input_ops = @import("input_ops.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Digital actions `act0` … on keys `Key 0` …, and axis actions `axis0` … on
/// keys `Axis 0` …: 200 in all.
const digital_count = 190;
const axis_count = 10;

/// `project.json` with the 200 actions.
fn manifest() ![]u8 {
    var text: std.Io.Writer.Allocating = .init(allocator);
    errdefer text.deinit();
    try text.writer.writeAll("{\"name\":\"Many\",\"engine\":\"0.1.0\",\"default_scene\":\"scenes/main.json\",\"input\":{");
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

/// What the game's own script sees: every action that went down, and every
/// axis action pushed, counted frame by frame.
const counting_script =
    \\function on_update(self, dt)
    \\  for i = 0, 189 do
    \\    if zigame.input.pressed("act" .. i) then zigame.vars.add("pressed", 1) end
    \\  end
    \\  for i = 0, 9 do
    \\    if zigame.input.axis("axis" .. i) > 0.5 then zigame.vars.add("pushed", 1) end
    \\  end
    \\end
;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "many" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Many", .{ .git = false });
        defer project.deinit();
        const text = try manifest();
        defer allocator.free(text);
        try project.writeFile("project.json", text);
        try project.writeFile("scripts/count.lua", counting_script);
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const ops = session.ops();
        _ = try ops.spawn(.{
            .name = "Counts",
            .components_json = "{\"Variables\":{\"vars\":[{\"name\":\"pressed\",\"number\":0},{\"name\":\"pushed\",\"number\":0}]}}",
        });
        _ = try ops.spawn(.{ .name = "Counter", .components_json = "{\"Script\":{\"path\":\"scripts/count.lua\"}}" });
        try ops.saveScene("scenes/main.json");
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn count(self: *Fixture, name: []const u8) f64 {
        const vars = components.variables_mod.tableConst(&self.session.world) orelse return -1;
        return (vars.get(name) orelse return -1).number;
    }
};

test "a project of 200 actions loads whole, and the game's script sees each one press on its own" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    // The 200, and the menu's and the join screen's eight.
    try expectEqual(@as(usize, digital_count + axis_count + 8), session.input_map.slice().len);
    const ops = session.ops();
    try ops.setPlayState(.playing);
    try ops.step(1);
    var name: [16]u8 = undefined;
    for (0..digital_count) |index| {
        try ops.injectInput(.{ .kind = .key, .name = try std.fmt.bufPrint(&name, "Key {d}", .{index}) });
        try ops.step(2);
    }
    for (0..axis_count) |index| {
        try ops.injectInput(.{ .kind = .key, .name = try std.fmt.bufPrint(&name, "Axis {d}", .{index}) });
        try ops.step(2);
    }
    try expectEqual(@as(f64, digital_count), fixture.count("pressed"));
    try expectEqual(@as(f64, axis_count), fixture.count("pushed"));
}

test "set_input_map takes a 200-action project's 201st action and its 250th, and each one presses" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const ops = session.ops();
    var name: [16]u8 = undefined;
    var key: [16]u8 = undefined;
    for (200..250) |index| {
        try ops.setInputMap(.{ .action = try std.fmt.bufPrint(&name, "more{d}", .{index}), .keys = &.{try std.fmt.bufPrint(&key, "Key {d}", .{index})} });
    }
    session.reloadInputMap();
    try expectEqual(@as(usize, 250 + 8), session.input_map.slice().len);
    try ops.setPlayState(.playing);
    for ([_]usize{ 200, 249 }) |index| {
        const action = try std.fmt.bufPrint(&name, "more{d}", .{index});
        try ops.injectInput(.{ .kind = .key, .name = try std.fmt.bufPrint(&key, "Key {d}", .{index}), .frames = 2 });
        try ops.step(1);
        try expect(input_ops.actionIsDown(session, action));
        try ops.step(2);
        try expect(!input_ops.actionIsDown(session, action));
    }
}

test "a replay presses a 200-action project's last actions by name" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const header =
        \\{"zigame_replay":1,"project":"Many","scene":"scenes/main.json","seed":1,"step":0.016666668,"engine":"0.1.0"}
        \\{"frame":2,"kind":"action","name":"act189","phase":"press","frames":1}
        \\{"frame":4,"kind":"action","name":"act150","phase":"press","frames":1}
        \\{"frame":6,"kind":"action","name":"axis9","phase":"press","frames":1}
        \\{"frame":10}
        \\
    ;
    try fixture.session.project.writeFile("replays/last.replay", header);
    const pressed = try fixture.session.ops().replay(allocator, .{ .path = "replays/last.replay" });
    defer Session.freeReplayResult(allocator, pressed);
    try expectEqual(@as(u32, 0), pressed.skipped_inputs);
    try fixture.session.project.writeFile("replays/none.replay",
        \\{"zigame_replay":1,"project":"Many","scene":"scenes/main.json","seed":1,"step":0.016666668,"engine":"0.1.0"}
        \\{"frame":10}
        \\
    );
    const still = try fixture.session.ops().replay(allocator, .{ .path = "replays/none.replay" });
    defer Session.freeReplayResult(allocator, still);
    // The presses reached the script, which counted them into the world.
    try expect(pressed.final_digest != still.final_digest);
}
