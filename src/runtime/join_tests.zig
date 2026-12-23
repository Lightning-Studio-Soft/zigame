//! The join screen's rules with no controller: a `haptics.RecordingDevice` is
//! the host's controllers, and `Host.frame` is what `zigame run`, the editor's
//! preview and the browser do with them every frame.
const std = @import("std");
const local_players = @import("local_players.zig");
const join = @import("join.zig");
const haptics = @import("haptics.zig");
const input_map = @import("input_map.zig");
const action_map = @import("action_map.zig");

const HostInput = input_map.HostInput;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A host with a keyboard and some controllers.
const Host = struct {
    controllers: local_players.Controllers = .{},
    device: haptics.RecordingDevice,
    /// What is held on each controller, by its place in `device.names`.
    pads: [4]HostInput = @splat(.{}),
    /// What is held on the keyboard and the mouse.
    keys: HostInput = .{},
    /// What reached player 1, and the others, on the last frame.
    first: HostInput = .{},
    others: local_players.OtherPlayers = .{},

    fn init(players: u8, names: []const []const u8) Host {
        var host = Host{ .device = .{ .names = names } };
        host.controllers.sync(host.device.device());
        host.controllers.setPlayers(players);
        return host;
    }

    fn frame(self: *Host) void {
        const device = self.device.device();
        self.controllers.sync(device);
        self.first = self.keys;
        self.others.clear();
        const players = local_players.Frame{ .controllers = &self.controllers, .first = &self.first, .others = &self.others };
        for (0..device.count()) |index| players.deliver(device.id(index).handle, &self.pads[index]);
        players.finish();
    }

    /// Hold `name` on pad `index` for a frame, then let go for a frame.
    fn tap(self: *Host, index: usize, name: []const u8) void {
        self.pads[index].add(name);
        self.frame();
        self.pads[index].clear();
        self.frame();
    }

    fn tapKey(self: *Host, name: []const u8) void {
        self.keys.add(name);
        self.frame();
        self.keys.clear();
        self.frame();
    }

    fn taken(self: *const Host) u8 {
        return self.controllers.taken();
    }

    fn reachedNobody(self: *const Host) bool {
        for (&self.others.held) |*held| {
            if (held.count != 0) return false;
        }
        return self.first.count == 0;
    }
};

test "the join screen: the first presses take seats 1 and 2 in the order they came, and reach nobody" {
    var host = Host.init(2, &.{ "Pad A", "Pad B" });
    host.frame();
    host.controllers.openJoin(1);
    try expect(host.controllers.joining);
    try expectEqual(@as(u8, 0), host.controllers.keyboard);
    host.frame();

    // Pad B is first: seat 1, though Pad A was plugged in first.
    host.pads[1].add("south");
    host.frame();
    try expectEqual(@as(u8, 1), host.controllers.rows[1].player);
    try expectEqual(@as(u8, 0), host.controllers.rows[0].player);
    try expect(host.reachedNobody());
    host.pads[1].clear();
    host.frame();
    try expect(host.controllers.joining);

    // The keyboard next: seat 2, and with every seat taken the screen is gone.
    host.keys.add("Space");
    host.frame();
    try expectEqual(@as(u8, 2), host.controllers.keyboard);
    try expect(!host.controllers.joining);
    try expect(host.reachedNobody());
    // Still held: it reaches nobody until it is let go.
    host.frame();
    try expect(host.reachedNobody());
    host.keys.clear();
    host.frame();

    // From now on the keys are player 2's, the pointer stays player 1's, and
    // Pad B is player 1.
    host.keys.add("Left");
    host.keys.pointer(10, 20, .{ true, false, false });
    host.pads[1].add("dpright");
    host.frame();
    try expect(host.others.held[0].contains("Left"));
    try expect(!host.first.contains("Left"));
    try expect(host.first.contains("dpright"));
    try expect(host.first.contains("Mouse1"));
    try expectEqual(@as(f32, 10), host.first.axis(input_map.mouse_x_axis));
    try expect(!host.others.held[0].contains("Mouse1"));
    try expectEqual(@as(f32, 0), host.others.held[0].axis(input_map.mouse_x_axis));
    // Pad A took no seat: nobody's.
    host.pads[1].clear();
    host.pads[0].add("south");
    host.frame();
    try expect(!host.first.contains("south") and !host.others.held[0].contains("south"));
}

test "the join screen: a held button counts once let go, B gives a seat back, Start ends it at the minimum" {
    var host = Host.init(2, &.{ "Pad A", "Pad B" });
    host.pads[0].add("south");
    host.frame();
    host.controllers.openJoin(2);
    host.frame();
    host.frame();
    try expectEqual(@as(u8, 0), host.controllers.rows[0].player);
    host.pads[0].clear();
    host.frame();
    host.tap(0, "south");
    try expectEqual(@as(u8, 1), host.controllers.rows[0].player);

    host.tap(0, "east");
    try expectEqual(@as(u8, 0), host.controllers.rows[0].player);
    try expectEqual(@as(?join.Holder, null), host.controllers.holder(1));
    host.tap(0, "south");
    try expectEqual(@as(u8, 1), host.controllers.rows[0].player);

    // One seat of the two it waits for: Start does nothing yet.
    host.tap(0, "start");
    try expect(host.controllers.joining);
    host.tapKey("Return");
    try expectEqual(@as(u8, 2), host.controllers.keyboard);
    try expect(!host.controllers.joining);

    // One person alone, with a minimum of one: Start (Enter) ends it.
    var alone = Host.init(2, &.{});
    alone.controllers.openJoin(1);
    alone.frame();
    alone.tapKey("Space");
    try expectEqual(@as(u8, 1), alone.controllers.keyboard);
    try expect(alone.controllers.joining);
    alone.tapKey("Return");
    try expect(!alone.controllers.joining);
    try expectEqual(@as(u8, 1), alone.controllers.taken());
    try expectEqual(@as(?join.Holder, null), alone.controllers.holder(2));
    // …and the keys are player 1's again, as in a game without the screen.
    alone.keys.add("Left");
    alone.frame();
    try expect(alone.first.contains("Left"));
    try expect(alone.controllers.keyboardHoldsFirst());
}

test "the join screen: a click takes the keyboard's seat and a second click plays (a phone's touch)" {
    var host = Host.init(2, &.{});
    host.controllers.openJoin(1);
    host.frame();
    host.keys.pointer(5, 5, .{ true, false, false });
    host.frame();
    try expectEqual(@as(u8, 1), host.controllers.keyboard);
    // Only where the pointer is reached the game.
    try expectEqual(@as(f32, 5), host.first.axis(input_map.mouse_x_axis));
    try expect(!host.first.contains("Mouse1"));
    host.keys.clear();
    host.keys.pointer(5, 5, .{ false, false, false });
    host.frame();
    host.keys.pointer(5, 5, .{ true, false, false });
    host.frame();
    try expect(!host.controllers.joining);
    // The click that ended it is not a click on the menu behind.
    host.frame();
    try expect(!host.first.contains("Mouse1"));
}

test "the join screen: a controller unplugged on it frees its seat, and one plugged in waits for a press" {
    var host = Host.init(3, &.{ "Pad A", "Pad B" });
    host.controllers.openJoin(1);
    host.frame();
    host.tap(0, "south");
    try expectEqual(@as(u8, 1), host.controllers.rows[0].player);
    host.device.names = &.{"Pad B"};
    host.frame();
    try expectEqual(@as(?join.Holder, null), host.controllers.holder(1));
    host.device.names = &.{ "Pad B", "Pad C" };
    host.frame();
    try expectEqual(@as(usize, 3), host.controllers.count);
    try expectEqual(@as(u8, 0), host.controllers.rows[2].player);
    host.tap(1, "south");
    try expectEqual(@as(u8, 1), host.controllers.rows[2].player);
    try expectEqual(@as(usize, 3), host.controllers.holder(1).?.device);
    try expect(host.controllers.joining);
}

test "without the join screen nothing changes: the keyboard is player 1 and the controllers are dealt" {
    var host = Host.init(2, &.{"Pad A"});
    host.frame();
    try expectEqual(@as(u8, 1), host.controllers.keyboard);
    try expectEqual(@as(u8, 2), host.controllers.rows[0].player);
    host.keys.add("Left");
    host.pads[0].add("south");
    host.frame();
    try expect(host.first.contains("Left"));
    try expect(host.others.held[0].contains("south"));
    try expect(!host.first.contains("south"));
}

test "a play test's press takes a seat as a person's does" {
    var host = Host.init(2, &.{ "Pad A", "Pad B" });
    try expect(!host.controllers.pressJoin(0, ""));
    host.controllers.openJoin(1);
    try expect(host.controllers.pressJoin(2, ""));
    try expectEqual(@as(u8, 1), host.controllers.rows[1].player);
    try expect(!host.controllers.pressJoin(5, ""));
    try expect(host.controllers.pressJoin(0, "Space"));
    try expectEqual(@as(u8, 2), host.controllers.keyboard);
    try expect(!host.controllers.joining);
    try expectEqualStrings(join.keyboard_name, host.controllers.holder(2).?.name);
    try expectEqualStrings("Pad B", host.controllers.holder(1).?.name);
}

/// A recording that keeps the rows it is given.
const Tape = struct {
    const Row = struct { kind: []const u8, phase: []const u8, value: f32, player: u8, in_use: bool, name: [16]u8 = @splat(0) };
    rows: [32]Row = undefined,
    count: usize = 0,

    pub fn addInput(self: *Tape, _: u64, request: @import("../harness/input.zig").Request) error{OutOfMemory}!void {
        var row = Row{ .kind = @tagName(request.kind), .phase = @tagName(request.phase), .value = request.value, .player = request.player, .in_use = request.in_use };
        @memcpy(row.name[0..@min(request.name.len, 16)], request.name[0..@min(request.name.len, 16)]);
        self.rows[self.count] = row;
        self.count += 1;
    }

    pub fn recordHostInput(_: *Tape, _: u64, _: u8, _: *HostInput, _: *const HostInput) error{OutOfMemory}!void {}

    fn countKind(self: *const Tape, kind: []const u8) usize {
        var found: usize = 0;
        for (self.rows[0..self.count]) |row| found += @intFromBool(std.mem.eql(u8, row.kind, kind));
        return found;
    }
};

test "a recording carries the join screen and the keyboard's seat, and a game without one records neither" {
    var host = Host.init(2, &.{"Pad A"});
    var tape = Tape{};
    var recorded = local_players.Recorded{};
    host.frame();
    try recorded.note(&tape, 0, &host.first, &host.others, &host.controllers);
    try expectEqual(@as(usize, 0), tape.countKind("join"));
    const before = tape.count;

    host.controllers.openJoin(1);
    host.frame();
    try recorded.note(&tape, 1, &host.first, &host.others, &host.controllers);
    try expectEqual(@as(usize, 1), tape.countKind("join"));
    try expectEqualStrings("join", tape.rows[before].kind);
    try expectEqualStrings("hold", tape.rows[before].phase);
    host.tapKey("Space");
    host.tap(0, "south");
    try recorded.note(&tape, 2, &host.first, &host.others, &host.controllers);
    try expectEqual(@as(usize, 2), tape.countKind("join"));
    // The keyboard's seat: nobody's as the screen came up, then seat 1.
    var seats: [4]u8 = undefined;
    var keyboard_rows: usize = 0;
    for (tape.rows[0..tape.count]) |row| {
        if (!std.mem.eql(u8, row.kind, "controller") or row.value != 0) continue;
        try expectEqualStrings(join.keyboard_name, std.mem.sliceTo(&row.name, 0));
        seats[keyboard_rows] = row.player;
        keyboard_rows += 1;
    }
    try std.testing.expectEqualSlices(u8, &.{ 0, 1 }, seats[0..keyboard_rows]);
}

const expectEqualStrings = std.testing.expectEqualStrings;

test "only the confirm buttons take a seat: A, Start, Enter, Space and a click do; B, Esc, another button, a key or a stick never do" {
    var host = Host.init(3, &.{ "Pad A", "Pad B" });
    host.controllers.openJoin(1);
    host.frame();
    host.tap(0, "west");
    host.pads[0].setAxis("leftx", 1);
    host.frame();
    host.pads[0].clear();
    host.frame();
    host.tapKey("A");
    try expectEqual(@as(?join.Holder, null), host.controllers.holder(1));
    host.tap(0, "south");
    try expectEqual(@as(u8, 1), host.controllers.rows[0].player);
    // Somebody is seated, so B on a pad with no seat is nothing at all.
    host.tap(1, "east");
    try expect(host.controllers.joining);
    try expectEqual(@as(u8, 0), host.controllers.rows[1].player);
    host.tap(1, "start");
    try expectEqual(@as(u8, 2), host.controllers.rows[1].player);
    host.tapKey("Space");
    try expectEqual(@as(u8, 3), host.controllers.keyboard);
    try expect(!host.controllers.joining);
}

test "a game names what takes a seat (input.join_actions): only Start, and A is then only a press" {
    var map = try action_map.fromManifestJson(std.testing.allocator, "{\"name\":\"X\",\"input\":{\"join_actions\":[\"ui_join_start\"]}}");
    defer map.deinit();
    var host = Host.init(2, &.{"Pad A"});
    host.controllers.bindings = &map;
    host.controllers.openJoin(1);
    host.frame();
    host.tap(0, "south");
    host.tapKey("Space");
    try expectEqual(@as(u8, 0), host.taken());
    host.tap(0, "start");
    try expectEqual(@as(u8, 1), host.controllers.rows[0].player);
    host.tapKey("Return");
    try expectEqual(@as(u8, 2), host.controllers.keyboard);
}

test "a join action on a chord takes a seat with all of it held, and not with its last key alone" {
    var map = try action_map.fromManifestJson(std.testing.allocator, "{\"name\":\"X\",\"input\":{\"join_actions\":[\"enter\"],\"enter\":{\"keys\":[\"Left Shift+J\"],\"buttons\":[\"leftshoulder+south\"]}}}");
    defer map.deinit();
    var host = Host.init(2, &.{"Pad A"});
    host.controllers.bindings = &map;
    host.controllers.openJoin(1);
    host.frame();
    host.tap(0, "south");
    host.tapKey("J");
    try expectEqual(@as(u8, 0), host.taken());
    host.pads[0].add("leftshoulder");
    host.tap(0, "south");
    try expectEqual(@as(u8, 1), host.controllers.rows[0].player);
    host.keys.add("Left Shift");
    host.tapKey("J");
    try expectEqual(@as(u8, 2), host.controllers.keyboard);
}

test "Back with nobody seated: the screen goes as cancelled, the seats are dealt as if it never came up, and the B reaches nobody" {
    var host = Host.init(2, &.{"Pad A"});
    host.frame();
    host.controllers.openJoin(1);
    host.frame();
    host.pads[0].add("east");
    host.frame();
    try expect(!host.controllers.joining);
    try expect(host.controllers.cancelled);
    // The project's own number of players (the built-in map's: one), dealt.
    try expectEqual(@as(u8, 1), host.controllers.players);
    try expectEqual(@as(u8, 1), host.controllers.keyboard);
    try expectEqual(@as(u8, 1), host.controllers.rows[0].player);
    // Still held: the B that went back is not a press on the title.
    host.frame();
    try expect(host.reachedNobody());
    host.pads[0].clear();
    host.frame();
    host.pads[0].add("east");
    host.frame();
    try expect(host.first.contains("east"));

    // The keyboard's Esc does the same.
    var keys = Host.init(2, &.{});
    keys.controllers.openJoin(1);
    keys.frame();
    keys.tapKey("Escape");
    try expect(!keys.controllers.joining);
    try expect(keys.controllers.cancelled);

    // With a seat taken, Back from a device with none is nothing, and the
    // seated one's gives the seat back and stays.
    var seated = Host.init(2, &.{"Pad A"});
    seated.controllers.openJoin(1);
    seated.frame();
    seated.tap(0, "south");
    seated.tapKey("Escape");
    try expect(seated.controllers.joining);
    seated.tap(0, "east");
    try expect(seated.controllers.joining);
    try expect(!seated.controllers.cancelled);
    try expectEqual(@as(u8, 0), seated.taken());
}

/// Run 9's game (round-fixes10): two hands at one keyboard, left WASD + F G H R,
/// right the arrows + J K L I; F and J take a seat.
const hands_map_json =
    \\{"name":"X","input":{
    \\  "local_players": 2,
    \\  "keyboard_hands": ["p1_", "p2_"],
    \\  "join_actions": ["ui_accept", "ui_join_start", "light"],
    \\  "p1_left": {"keys": ["A"]}, "p1_right": {"keys": ["D"]}, "p1_up": {"keys": ["W"]}, "p1_down": {"keys": ["S"]},
    \\  "p1_light": {"keys": ["F"]}, "p1_medium": {"keys": ["G"]}, "p1_heavy": {"keys": ["H"]}, "p1_throw": {"keys": ["R"]},
    \\  "p2_left": {"keys": ["Left"]}, "p2_right": {"keys": ["Right"]}, "p2_up": {"keys": ["Up"]}, "p2_down": {"keys": ["Down"]},
    \\  "p2_light": {"keys": ["J"]}, "p2_medium": {"keys": ["K"]}, "p2_heavy": {"keys": ["L"]}, "p2_throw": {"keys": ["I"]},
    \\  "pause": {"keys": ["Escape"], "buttons": ["start"]}
    \\}}
;

test "one keyboard, two people: each hand takes its own seat with its own join key, and its keys then reach that seat" {
    var map = try action_map.fromManifestJson(std.testing.allocator, hands_map_json);
    defer map.deinit();
    var host = Host.init(2, &.{});
    host.controllers.bindings = &map;
    host.controllers.openJoin(1);
    host.frame();
    // A hand's key that is not a join key takes nothing; nor do Enter or
    // Space, which are no hand's.
    host.tapKey("W");
    host.tapKey("Left");
    try expectEqual(@as(u8, 0), host.taken());
    // The right hand first: seat 1, by its own name.
    host.tapKey("J");
    try expectEqual(@as(u8, 1), host.taken());
    const right = host.controllers.holder(1).?;
    try expectEqualStrings("Right hand", right.name);
    try expectEqual(join.keyboard_device, right.device);
    try expectEqual(@as(u8, 2), right.hand);
    try expect(host.controllers.joining);
    // Then the left: seat 2, every seat taken, the screen goes.
    host.tapKey("F");
    try expectEqualStrings("Left hand", host.controllers.holder(2).?.name);
    try expect(!host.controllers.joining);
    try expect(host.reachedNobody());

    // Each hand's keys reach its own seat; a key no hand owns (Esc) the
    // lowest seat a hand holds; the pointer stays player 1's.
    host.keys.add("D");
    host.keys.add("Left");
    host.keys.add("Escape");
    host.keys.pointer(3, 4, .{ false, false, false });
    host.frame();
    try expect(host.others.held[0].contains("D"));
    try expect(!host.first.contains("D"));
    try expect(host.first.contains("Left"));
    try expect(host.first.contains("Escape"));
    try expect(!host.others.held[0].contains("Left"));
    try expectEqual(@as(f32, 3), host.first.axis(input_map.mouse_x_axis));
    try expectEqual(@as(?usize, 1), host.controllers.handAt(1));
    try expectEqual(@as(?usize, 0), host.controllers.handAt(2));
}

test "keyboard hands: Esc gives the keyboard's seats back, and a pad and a hand share the screen" {
    var map = try action_map.fromManifestJson(std.testing.allocator, hands_map_json);
    defer map.deinit();
    var host = Host.init(2, &.{"Pad A"});
    host.controllers.bindings = &map;
    host.controllers.openJoin(1);
    host.frame();
    host.tapKey("F");
    try expectEqual(@as(u8, 1), host.taken());
    host.tapKey("Escape");
    try expectEqual(@as(u8, 0), host.taken());
    try expect(host.controllers.joining);
    host.tap(0, "south");
    host.tapKey("J");
    try expectEqualStrings("Pad A", host.controllers.holder(1).?.name);
    try expectEqualStrings("Right hand", host.controllers.holder(2).?.name);
    try expect(!host.controllers.joining);
    // The play test's door: the keyboard's key names the hand.
    var tested = Host.init(2, &.{});
    tested.controllers.bindings = &map;
    tested.controllers.openJoin(1);
    try expect(tested.controllers.pressJoin(0, "J"));
    try expectEqualStrings("Right hand", tested.controllers.holder(1).?.name);
    // Left out, the next hand with no seat presses its own join key.
    try expect(tested.controllers.pressJoin(0, ""));
    try expectEqualStrings("Left hand", tested.controllers.holder(2).?.name);
    // A Stop deals them again: the whole keyboard is player 1.
    tested.controllers.forgetJoin();
    try expectEqual(@as(u8, 1), tested.controllers.keyboard);
    try expectEqual(@as(?usize, null), tested.controllers.handAt(1));
}

test "a recording carries each hand's seat by its prefix" {
    var map = try action_map.fromManifestJson(std.testing.allocator, hands_map_json);
    defer map.deinit();
    var host = Host.init(2, &.{});
    host.controllers.bindings = &map;
    var tape = Tape{};
    var recorded = local_players.Recorded{};
    host.frame();
    try recorded.note(&tape, 0, &host.first, &host.others, &host.controllers);
    host.controllers.openJoin(1);
    host.frame();
    host.tapKey("J");
    host.tapKey("F");
    try recorded.note(&tape, 1, &host.first, &host.others, &host.controllers);
    var found: usize = 0;
    for (tape.rows[0..tape.count]) |row| {
        if (!std.mem.eql(u8, row.kind, "controller") or row.value != 0) continue;
        const name = std.mem.sliceTo(&row.name, 0);
        if (std.mem.eql(u8, name, "p2_")) {
            try expectEqual(@as(u8, 1), row.player);
            found += 1;
        } else if (std.mem.eql(u8, name, "p1_")) {
            try expectEqual(@as(u8, 2), row.player);
            found += 1;
        }
    }
    try expectEqual(@as(usize, 2), found);
}

// ─── As the game runs (`input.drop_in`, `input.lost_controller`) ────────────

/// A host of a game whose map says `input`, for `players`, already dealt.
fn hostOf(map: *const action_map.ActionMap, players: u8, names: []const []const u8) Host {
    var host = Host.init(players, names);
    host.controllers.bindings = map;
    host.controllers.dealIfChanged();
    return host;
}

test "people join as the game runs: the first touch of all is player 1's, and every other device takes a place with a join button" {
    var map = try action_map.fromManifestJson(std.testing.allocator, "{\"name\":\"X\",\"input\":{\"drop_in\":true}}");
    defer map.deinit();
    var host = hostOf(&map, 3, &.{ "Pad A", "Pad B" });
    host.frame();
    try expectEqual(@as(u8, 0), host.controllers.rows[0].player);
    try expectEqual(@as(u8, 1), host.controllers.keyboard);

    // Pad B's stick is the first thing anybody touches: it is player 1's, and
    // the push itself is the game's already.
    host.pads[1].setAxis("leftx", 1);
    host.frame();
    try expectEqual(@as(u8, 1), host.controllers.rows[1].player);
    try expectEqual(@as(u8, 0), host.controllers.keyboard);
    try expectEqual(@as(f32, 1), host.first.axis("leftx"));

    // Pad A: only a join button takes a place, and that press is nobody's.
    host.tap(0, "east");
    try expectEqual(@as(u8, 0), host.controllers.rows[0].player);
    host.pads[1].clear();
    host.pads[0].add("south");
    host.frame();
    try expectEqual(@as(u8, 2), host.controllers.rows[0].player);
    try expect(host.reachedNobody());
    host.frame();
    try expect(host.reachedNobody());
    host.pads[0].clear();
    host.frame();
    host.pads[0].add("south");
    host.frame();
    try expect(host.others.held[0].contains("south"));
    host.pads[0].clear();

    // The keyboard: a click joins nobody, the pointer being player 1's; Space
    // does, and then its keys are player 3's.
    host.tapKey("D");
    try expect(host.reachedNobody());
    host.keys.add("Mouse1");
    host.frame();
    try expectEqual(@as(u8, 0), host.controllers.keyboard);
    try expect(host.first.contains("Mouse1"));
    host.keys.clear();
    host.keys.add("Space");
    host.frame();
    try expectEqual(@as(u8, 3), host.controllers.keyboard);
    try expect(host.reachedNobody());
    host.keys.clear();
    host.frame();
    host.keys.add("D");
    host.frame();
    try expect(host.others.held[1].contains("D"));
    try expect(!host.first.contains("D"));
}

test "people join as the game runs: who began on the keyboard stays player 1, and a third controller finds every place taken" {
    var map = try action_map.fromManifestJson(std.testing.allocator, "{\"name\":\"X\",\"input\":{\"drop_in\":true}}");
    defer map.deinit();
    var host = hostOf(&map, 2, &.{ "Pad A", "Pad B" });
    host.tapKey("D");
    host.tap(0, "start");
    try expectEqual(@as(u8, 1), host.controllers.keyboard);
    try expectEqual(@as(u8, 2), host.controllers.rows[0].player);
    host.tap(1, "south");
    try expectEqual(@as(u8, 0), host.controllers.rows[1].player);
    // The next run begins with player 1 alone again.
    host.controllers.forgetJoin();
    try expectEqual(@as(u8, 0), host.controllers.rows[0].player);
    // …and a game for one has no place to take.
    host.controllers.setPlayers(1);
    try expect(!host.controllers.dropsIn());
    try expectEqual(@as(u8, 1), host.controllers.rows[1].player);
}

test "a player leaves as the game runs, and comes back with a press once theirs was let go" {
    var map = try action_map.fromManifestJson(std.testing.allocator, "{\"name\":\"X\",\"input\":{\"drop_in\":true}}");
    defer map.deinit();
    var host = hostOf(&map, 2, &.{"Pad A"});
    host.tapKey("D");
    host.tap(0, "south");
    // The A that pressed "Leave" in a menu is still down.
    host.pads[0].add("south");
    host.frame();
    try expect(host.controllers.vacate(2));
    try expect(!host.controllers.vacate(2));
    host.frame();
    host.frame();
    try expectEqual(@as(u8, 0), host.controllers.rows[0].player);
    host.pads[0].clear();
    host.frame();
    host.tap(0, "south");
    try expectEqual(@as(u8, 2), host.controllers.rows[0].player);
    // The keyboard gives its place up too.
    try expect(host.controllers.vacate(1));
    try expectEqual(@as(u8, 0), host.controllers.keyboard);
    host.frame();
    host.tapKey("Space");
    try expectEqual(@as(u8, 1), host.controllers.keyboard);
    try expect(!host.controllers.vacate(0));
    try expect(!host.controllers.vacate(3));
}

test "a hand of a split keyboard joins as the game runs, and its key counts once it was let go" {
    var map = try action_map.fromManifestJson(std.testing.allocator, hands_map_json);
    defer map.deinit();
    map.pads.drop_in = true;
    var host = hostOf(&map, 3, &.{});
    host.controllers.openJoin(1);
    host.frame();
    host.tapKey("F");
    host.controllers.endJoin();
    host.frame();
    host.keys.add("D");
    host.keys.add("J");
    host.frame();
    try expectEqual(@as(?usize, 1), host.controllers.handAt(2));
    // The other hand plays on meanwhile.
    try expect(host.first.contains("D"));
    try expect(!host.others.held[0].contains("J"));
    host.frame();
    try expect(!host.others.held[0].contains("J"));
    host.keys.clear();
    host.frame();
    host.keys.add("J");
    host.frame();
    try expect(host.others.held[0].contains("J"));
}

test "a play test's press joins as the game runs, and says when it joined nobody" {
    var map = try action_map.fromManifestJson(std.testing.allocator, "{\"name\":\"X\",\"input\":{\"drop_in\":true}}");
    defer map.deinit();
    var host = hostOf(&map, 2, &.{ "Pad A", "Pad B" });
    try expect(host.controllers.pressJoin(0, ""));
    try expectEqual(@as(u8, 1), host.controllers.keyboard);
    try expect(!host.controllers.pressJoin(1, "east"));
    try expect(host.controllers.pressJoin(1, ""));
    try expectEqual(@as(u8, 2), host.controllers.rows[0].player);
    try expect(!host.controllers.pressJoin(1, ""));
    try expect(!host.controllers.pressJoin(2, ""));
    try expect(!host.controllers.pressJoin(7, ""));
    // The place it left is the next one's.
    try expect(host.controllers.unplug(1));
    try expect(host.controllers.pressJoin(2, ""));
    try expectEqual(@as(u8, 2), host.controllers.rows[1].player);
}

test "in a game that waits for a lost controller a spare one takes its place with a press, and no other place" {
    var map = try action_map.fromManifestJson(std.testing.allocator, "{\"name\":\"X\",\"input\":{\"lost_controller\":\"pause\"}}");
    defer map.deinit();
    for ([_]bool{ false, true }) |waits| {
        var host = Host.init(2, &.{ "Pad A", "Pad B", "Pad C" });
        if (waits) host.controllers.bindings = &map;
        host.tap(1, "west");
        host.tap(2, "south");
        try expectEqual(@as(u8, 0), host.controllers.rows[2].player);
        // Pad B is gone; the key its device knows it by stays.
        try expect(host.controllers.unplug(2));
        host.device.names = &.{ "Pad A", "Pad C" };
        host.controllers.rows[2].id = host.device.device().id(1);
        host.tap(1, "west");
        try expectEqual(@as(u8, 0), host.controllers.rows[2].player);
        host.tap(1, "south");
        try expectEqual(@as(u8, if (waits) 2 else 0), host.controllers.rows[2].player);
        try expectEqual(@as(u8, if (waits) 0 else 2), host.controllers.rows[1].player);
    }
}

test "the controller a player used last is the one they miss, and a recording says so only in a game that waits for it" {
    var map = try action_map.fromManifestJson(std.testing.allocator, "{\"name\":\"X\",\"input\":{\"lost_controller\":\"pause\"}}");
    defer map.deinit();
    for ([_]bool{ false, true }) |waits| {
        var host = Host.init(1, &.{ "Pad A", "Pad B" });
        if (waits) host.controllers.bindings = &map;
        host.frame();
        try expect(!host.controllers.rows[0].in_use and !host.controllers.rows[1].in_use);
        host.tap(0, "south");
        host.tap(1, "south");
        try expect(!host.controllers.rows[0].in_use and host.controllers.rows[1].in_use);
        var tape = Tape{};
        var recorded = local_players.Recorded{};
        try recorded.note(&tape, 0, &host.first, &host.others, &host.controllers);
        const before = tape.count;
        for (tape.rows[0..before]) |row| try expect(!row.in_use);
        try expect(host.controllers.unplug(1));
        try expect(host.controllers.unplug(2));
        try recorded.note(&tape, 1, &host.first, &host.others, &host.controllers);
        try expectEqual(before + 2, tape.count);
        try expect(!tape.rows[before].in_use);
        try expectEqual(waits, tape.rows[before + 1].in_use);
    }
}
