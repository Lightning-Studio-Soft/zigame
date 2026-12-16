//! Input frames: what a slot pressed becomes 24 bytes, and those 24 bytes put
//! the same actions into any slot's snapshot.
const std = @import("std");
const input_frame = @import("input_frame.zig");
const action_map = @import("../runtime/action_map.zig");
const input_snapshot = @import("../scripting/input.zig");

const InputFrame = input_frame.InputFrame;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApprox = std.testing.expectApproxEqAbs;

test "a frame is captured from a slot's resolved actions and applied to another slot the same way" {
    const map = &action_map.builtin_map;
    var pressed: input_snapshot.InputSnapshot = .{};
    try pressed.setKey("Space", true);
    try pressed.setKey("Right", true);
    try pressed.setAxis("lefty", 1);
    map.apply(&pressed);
    const frame = InputFrame.capture(map, &pressed);
    try expect(!frame.isEmpty());
    try expect(frame.buttons & (@as(u64, 1) << InputFrame.buttonIndex(map, "jump").?) != 0);
    try expect(frame.buttons & (@as(u64, 1) << InputFrame.buttonIndex(map, "right").?) != 0);
    try expect(frame.buttons & (@as(u64, 1) << InputFrame.buttonIndex(map, "fire").?) == 0);
    // Right is also Horizontal's positive end; the stick's lefty is Vertical's
    // negative one (the map binds "-lefty").
    try expectApprox(@as(f32, 1), input_frame.dequantise(frame.axes[input_frame.axisIndex(map, "Horizontal").?]), 0.001);
    try expectApprox(@as(f32, -1), input_frame.dequantise(frame.axes[input_frame.axisIndex(map, "Vertical").?]), 0.001);

    // The same frame into an empty snapshot on another machine: the actions
    // read identically, and no raw key was ever there.
    var other: input_snapshot.InputSnapshot = .{};
    frame.apply(map, &other);
    try expect(other.actionDown("jump"));
    try expect(other.actionDown("right"));
    try expect(other.actionPressed("jump"));
    try expect(!other.actionDown("fire"));
    try expectApprox(@as(f32, 1), other.axis("Horizontal"), 0.001);
    try expectApprox(@as(f32, -1), other.axis("Vertical"), 0.001);
    try expect(!other.isDown("Space"));
    // Captured back from that snapshot it is the same frame.
    try expect(InputFrame.capture(map, &other).eql(frame));
    // A release is a frame too: the edge shows on the next apply.
    other.endFrame();
    InputFrame.empty.apply(map, &other);
    try expect(other.actionReleased("jump"));
    try expect(!other.actionDown("right"));
}

test "a frame round-trips through its 24 bytes, and short bytes are refused" {
    var frame = InputFrame{ .buttons = 0x8000_0000_A5A5_0001 };
    frame.axes[0] = 32767;
    frame.axes[3] = -32768;
    frame.axes[7] = 7;
    var wire: [input_frame.wire_len]u8 = undefined;
    frame.encode(&wire);
    const back = try InputFrame.decode(&wire);
    try expect(back.eql(frame));
    try std.testing.expectError(error.Malformed, InputFrame.decode(wire[0 .. wire.len - 1]));
    try expectEqual(@as(usize, 24), input_frame.wire_len);
}

test "quantising clamps and rounds, and is exact on the way back" {
    try expectEqual(@as(i16, 32767), input_frame.quantise(1));
    try expectEqual(@as(i16, 32767), input_frame.quantise(7));
    try expectEqual(@as(i16, -32767), input_frame.quantise(-1));
    try expectEqual(@as(i16, 0), input_frame.quantise(std.math.nan(f32)));
    try expectEqual(@as(i16, 0), input_frame.quantise(0));
    var value: i32 = -32767;
    while (value < 32767) : (value += 1000) {
        const narrow: i16 = @intCast(value);
        try expectEqual(narrow, input_frame.quantise(input_frame.dequantise(narrow)));
    }
}

test "setButton and setAxis name actions by the map, and ignore names it has not got" {
    const map = &action_map.builtin_map;
    var frame = InputFrame{};
    frame.setButton(map, "jump", true);
    frame.setButton(map, "teleport", true);
    frame.setAxis(map, "Vertical", 1);
    frame.setAxis(map, "Warp", 1);
    try expect(!frame.isEmpty());
    var snapshot: input_snapshot.InputSnapshot = .{};
    frame.apply(map, &snapshot);
    try expect(snapshot.actionDown("jump"));
    try expectApprox(@as(f32, 1), snapshot.axis("Vertical"), 0.001);
    frame.setButton(map, "jump", false);
    try expect(frame.buttons == 0);
}

// A frame's first page holds 64 actions (Run 8's fighter filled 32), a bit
// for each; a map of more takes more pages (below).
test "a frame carries the 40th action of a 40-action map, and the 64th of a full one" {
    var map = action_map.ActionMap{};
    var name: [16]u8 = undefined;
    var key: [16]u8 = undefined;
    for (0..action_map.inline_actions) |index| {
        const action = (try map.ensure(std.testing.allocator, try std.fmt.bufPrint(&name, "act{d}", .{index}))).?;
        try expect(action.bind(.key, try std.fmt.bufPrint(&key, "Key {d}", .{index}), 1));
    }
    for ([_]usize{ 39, action_map.inline_actions - 1 }) |index| {
        var pressed: input_snapshot.InputSnapshot = .{};
        try pressed.setKey(try std.fmt.bufPrint(&key, "Key {d}", .{index}), true);
        map.apply(&pressed);
        const frame = InputFrame.capture(&map, &pressed);
        var wire: [input_frame.wire_len]u8 = undefined;
        frame.encode(&wire);
        var other: input_snapshot.InputSnapshot = .{};
        (try InputFrame.decode(&wire)).apply(&map, &other);
        try expect(other.actionDown(try std.fmt.bufPrint(&name, "act{d}", .{index})));
        try expect(!other.actionDown("act0"));
    }
}

// ─── Frames of more than one page ────────

const allocator = std.testing.allocator;

/// A project's map of `digital` digital and `axes` axis actions as its file
/// declares them (the menu's and the join screen's eight `ui_` ones join).
fn mapOf(digital: usize, axes: usize) !action_map.ActionMap {
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try text.writer.writeAll("{\"name\":\"X\",\"input\":{");
    for (0..digital) |index| try text.writer.print("\"act{d}\":{{\"keys\":[\"Key {d}\"]}},", .{ index, index });
    for (0..axes) |index| try text.writer.print("\"axis{d}\":{{\"kind\":\"axis\",\"keys\":[\"Axis {d}\"]}},", .{ index, index });
    try text.writer.writeAll("\"last\":{\"keys\":[\"Z\"]}}}");
    return action_map.fromManifestJson(allocator, text.written());
}

/// The rows a snapshot borrows for a map past its own tables.
const Lent = struct {
    keys: []input_snapshot.KeyState,
    axes: []input_snapshot.AxisState,
    actions: []input_snapshot.KeyState,

    fn init(map: *const action_map.ActionMap) !Lent {
        const rows = try map.snapshotRows(allocator);
        return .{
            .keys = try allocator.alloc(input_snapshot.KeyState, rows.keys),
            .axes = try allocator.alloc(input_snapshot.AxisState, rows.axes),
            .actions = try allocator.alloc(input_snapshot.KeyState, rows.actions),
        };
    }

    fn deinit(self: *Lent) void {
        allocator.free(self.keys);
        allocator.free(self.axes);
        allocator.free(self.actions);
    }
};

test "a frame of 200 actions is four pages, in its map's own length on the wire; another length, or a bit past the map, is refused" {
    // 189 digital, 10 axis and `last`: 200, then the eight `ui_` ones.
    var map = try mapOf(189, 10);
    defer map.deinit();
    const shape = input_frame.Shape.of(&map);
    try expectEqual(input_frame.Shape{ .buttons = 198, .axes = 10 }, shape);
    try expectEqual(@as(usize, 4), shape.pages());
    try expectEqual(@as(usize, 25 + 20), shape.wireLen());
    var lent = try Lent.init(&map);
    defer lent.deinit();
    var pressed: input_snapshot.InputSnapshot = .{};
    pressed.lend(.{ .keys = lent.keys, .axes = lent.axes, .actions = lent.actions });
    try pressed.setKey("Key 188", true);
    try pressed.setKey("Axis 9", true);
    map.apply(&pressed);
    var frame: [4]InputFrame = undefined;
    input_frame.capturePages(&map, &pressed, &frame);
    var wire: [45]u8 = undefined;
    shape.encode(&frame, &wire);
    var back: [4]InputFrame = undefined;
    try shape.decode(&wire, &back);
    try expect(input_frame.eqlPages(&frame, &back));
    var other_lent = try Lent.init(&map);
    defer other_lent.deinit();
    var other: input_snapshot.InputSnapshot = .{};
    other.lend(.{ .keys = other_lent.keys, .axes = other_lent.axes, .actions = other_lent.actions });
    input_frame.applyPages(&back, &map, &other);
    try expect(other.actionDown("act188") and !other.actionDown("act0") and !other.actionDown("last"));
    try expectApprox(@as(f32, 1), other.axis("axis9"), 1e-4);
    try expectApprox(@as(f32, 0), other.axis("axis8"), 1e-4);
    // Another length is another game's frame.
    try std.testing.expectError(error.Malformed, shape.decode(wire[0..44], &back));
    var longer: [46]u8 = @splat(0);
    @memcpy(longer[0..45], &wire);
    try std.testing.expectError(error.Malformed, shape.decode(&longer, &back));
    // So is a bit past the 198th digital action.
    wire[24] |= 0x40;
    try std.testing.expectError(error.Malformed, shape.decode(&wire, &back));
}

test "a frame's bytes on the wire follow the map: 20 actions 11, 64 actions 24, 200 actions 45 (every map 24 before)" {
    const counts = [_][3]usize{ .{ 15, 4, 11 }, .{ 55, 8, 24 }, .{ 189, 10, 45 } };
    for (counts) |count| {
        var map = try mapOf(count[0], count[1]);
        defer map.deinit();
        const shape = input_frame.Shape.of(&map);
        std.debug.print("{d} actions and the 8 ui_ ones ({d} digital, {d} axis): {d} page(s), {d} bytes\n", .{ count[0] + count[1] + 1, shape.buttons, shape.axes, shape.pages(), shape.wireLen() });
        try expectEqual(count[2], shape.wireLen());
    }
}

test "frames past the network's pages are clipped to the first 2,048 digital and 256 axis actions, and still fit a datagram" {
    const huge = input_frame.Shape{ .buttons = 5000, .axes = 400 };
    const carried = huge.network();
    try expectEqual(input_frame.Shape{ .buttons = 2048, .axes = 256 }, carried);
    try expectEqual(input_frame.max_pages, carried.pages());
    try expect(carried.wireLen() + 1 + 17 <= @import("channel.zig").max_message_len);
}

test "a container of frames costs an ordinary game nothing past its one page, and holds a wide map's pages once widened" {
    var frames: input_frame.Frames(4) = .{};
    defer frames.deinit();
    try expectEqual(@as(usize, 1), frames.at(2).len);
    try frames.widen(allocator, 1);
    try expect(frames.allocator == null);
    try frames.widen(allocator, 3);
    try expectEqual(@as(usize, 3), frames.at(3).len);
    try expectEqual(@as(usize, 6), frames.run(1, 2).len);
    frames.at(1)[2].buttons = 5;
    try expectEqual(@as(u64, 5), frames.run(1, 2)[2].buttons);
}
