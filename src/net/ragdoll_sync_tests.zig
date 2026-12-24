//! **Characters that fall, over a real match** (docs/NETWORKING.md →
//! "Characters that fall"): a host and two clients, 150 ms each way, 20 ms
//! jitter and 5 % of the packets lost. A script of the host's shoots two of the
//! players off the ledges they stand on. Measured on the joints every machine
//! draws, tick by tick: they lie in the same place on all three, none jumps,
//! and the host's replay is the same.
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const climb = @import("../animation/climb_fixture.zig");
const channel_mod = @import("channel.zig");
const input_frame_mod = @import("input_frame.zig");
const live_mod = @import("live.zig");
const quantize = @import("quantize.zig");
const replication = @import("replication.zig");
const sim_harness = @import("sim_harness.zig");
const sim_network = @import("sim_network.zig");
const ragdoll_eye = @import("ragdoll_eye.zig");
const test_project = @import("state_sync_test_project.zig");
const ragdoll_control = @import("../physics/ragdoll_control.zig");
const net_ops = @import("../ops/net_ops.zig");
const ops_mod = @import("../ops/ops.zig");
const Driver = @import("driver.zig").Driver;

const Session = ops_mod.Session;
const InputFrame = input_frame_mod.InputFrame;
const Look = ragdoll_eye.Look;
const State = components.ragdoll_mod.State;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const machines = 3;
const heroes = 3;
const climber = "assets/climber.glb";

/// Walks to the right while its slot presses it, and tells what it hears of its
/// own fall by an entity of that name.
const walker_script =
    \\function on_start(self)
    \\  self.state.slot = self:get("PlayerSlot").slot
    \\  for _, name in ipairs({ "ragdoll_fell", "ragdoll_settled", "ragdoll_up", "ragdoll_hit" }) do
    \\    zigame.on(name, function(event)
    \\      if event.source == zigame.world.find("Hero" .. self.state.slot) then zigame.world.spawn(name) end
    \\    end)
    \\  end
    \\end
    \\function on_update(self, dt)
    \\  local x = 0
    \\  if zigame.input.player(self.state.slot).action("right") then x = 1.5 end
    \\  zigame.physics.move(self.id, { x = x, y = 0, z = 0 })
    \\end
;

/// The host's: a light push on the third player's arm, then the second one is
/// shot in the shoulder as it walks, and the third in the other.
const judge_script =
    \\function on_start(self)
    \\  self.state.tick = 0
    \\end
    \\function on_update(self, dt)
    \\  self.state.tick = self.state.tick + 1
    \\  local function shoot(name, part, x, y, z)
    \\    zigame.ragdoll.push(zigame.world.find(name), { x = x, y = y, z = z }, part)
    \\  end
    \\  if self.state.tick == 60 then shoot("Hero3", "left arm", 0, 0, -25) end
    \\  if self.state.tick == 120 then shoot("Hero2", "left arm", 0, 30, 190) end
    \\  if self.state.tick == 150 then shoot("Hero3", "right arm", 0, 30, -190) end
    \\end
;

fn heroJson(comptime slot: u8, comptime x: []const u8) []const u8 {
    return std.fmt.comptimePrint("{{\"Transform\":{{\"position\":[{s},1.9,0]}},\"CharacterBody\":{{\"height\":1.8,\"radius\":0.3,\"layer\":\"players\"}},\"PlayerSlot\":{{\"slot\":{d}}},\"Script\":{{\"path\":\"scripts/walker.lua\"}},\"Replicated\":{{}}}}", .{ x, slot });
}

const model_json = "{\"Transform\":{\"position\":[0,-0.9,0]},\"MeshRenderer\":{\"mesh\":\"assets/climber.glb\"},\"Animator\":{\"clip\":\"Idle\"}," ++
    "\"Ragdoll\":{\"from_back\":\"Idle\",\"from_front\":\"Idle\",\"get_up_after\":1.2},\"Replicated\":{\"fields\":\"Animator, Ragdoll\",\"velocity\":false}}";

fn ledgeJson(comptime x: []const u8) []const u8 {
    return "{\"Transform\":{\"position\":[" ++ x ++ ",0.5,0],\"scale\":[5,1,1.2]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"ground\"},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"box\",\"size\":[2.5,0.5,0.6]}}";
}

const extras = [_]test_project.Extra{
    .{ .name = "Ledge1", .json = ledgeJson("-8") },
    .{ .name = "Ledge2", .json = ledgeJson("0") },
    .{ .name = "Ledge3", .json = ledgeJson("8") },
    .{ .name = "Hero1", .json = heroJson(1, "-9.5") },
    .{ .name = "Model1", .json = model_json, .parent = "Hero1" },
    .{ .name = "Hero2", .json = heroJson(2, "-1.5") },
    .{ .name = "Model2", .json = model_json, .parent = "Hero2" },
    .{ .name = "Hero3", .json = heroJson(3, "6.5") },
    .{ .name = "Model3", .json = model_json, .parent = "Hero3" },
};

/// The project; `judge` is what the host's own script does.
fn createProject(judge: []const u8) !test_project.Created {
    const glb = try climb.climberGlb(allocator);
    defer allocator.free(glb);
    return test_project.createWith(.{
        .players = 0,
        .crates = 0,
        .dropper = false,
        .extra = &(extras ++ [_]test_project.Extra{.{ .name = "Judge", .json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/judge.lua\"}}" }}),
        .files = &.{ .{ climber, glb }, .{ "scripts/walker.lua", walker_script }, .{ "scripts/judge.lua", judge } },
    });
}

const Eye = struct {
    looks: [machines][heroes]Look = @splat(@splat(.{})),
    /// What each player's own machine heard: fell, settled, up, hit.
    heard: [machines][4]u32 = @splat(@splat(0)),
    arena: std.heap.ArenaAllocator = .init(allocator),
    failed: ?anyerror = null,

    fn deinit(self: *Eye) void {
        self.arena.deinit();
    }

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, _: *Driver) void {
        const self: *Eye = @ptrCast(@alignCast(ctx));
        self.look(slot - 1, tick, session) catch |err| {
            self.failed = err;
        };
    }

    fn look(self: *Eye, machine: usize, tick: u64, session: *Session) !void {
        _ = self.arena.reset(.retain_capacity);
        for (&self.looks[machine], [_][]const u8{ "Model1", "Model2", "Model3" }) |*seen, name| try seen.at(self.arena.allocator(), tick, session, name);
        for (&self.heard[machine], [_][]const u8{ "ragdoll_fell", "ragdoll_settled", "ragdoll_up", "ragdoll_hit" }) |*count, name| count.* = test_project.countNamed(session, name);
    }

    /// The second player walks to the right from the start.
    fn drive(_: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        var frame = InputFrame{};
        if (slot == 2 and tick > 40) frame.setButton(&session.input_map, "right", true);
        return frame;
    }
};

fn match(root: []const u8, eye: *Eye, ticks: u64) !sim_harness.Report {
    return sim_harness.run(allocator, std.testing.io, root, .{
        .model = .state_sync,
        .peers = machines,
        .players = heroes,
        .ticks = ticks,
        .conditions = .{ .latency_ms = 150, .jitter_ms = 20, .loss_percent = 5 },
        .seed = 91,
        .verify_replay = true,
        .drive = .{ .ctx = eye, .call = Eye.drive },
        .watch = .{ .ctx = eye, .call = Eye.watch },
    });
}

test "characters shot off a ledge lie in the same place on every machine, and none jumps there" {
    var project = try createProject(judge_script);
    defer project.deinit();
    var eye = Eye{};
    defer eye.deinit();
    const ticks = 660;
    var report = try match(project.root, &eye, ticks);
    defer report.deinit(allocator);
    {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try report.writeText(&out.writer);
        std.debug.print("\n{s}", .{out.written()});
    }
    if (eye.failed) |err| return err;
    for (0..machines) |machine| {
        for (0..heroes) |hero| {
            const seen = &eye.looks[machine][hero];
            const truth = &eye.looks[0][hero];
            const apart = if (seen.lay != null and truth.lay != null) seen.lay.?.from(&truth.lay.?) else -1;
            std.debug.print("[match] machine {d}, hero {d}: falls {d}, at {d}, rises {d}, stands {d}; lies {d:.4} m from the host's; at most {d:.3} m a tick (tick {d}), {s} jumps {d:.3} m (tick {d})\n", .{ machine + 1, hero + 1, seen.falls, seen.fell_at, seen.rose_at, seen.stood_at, apart, seen.going.fastest, seen.going.fastest_at, seen.jumperName(), seen.going.jump, seen.going.jump_at });
        }
        std.debug.print("[match] machine {d} hears of its own: fell {d}, settled {d}, up {d}, hit {d}\n", .{ machine + 1, eye.heard[machine][0], eye.heard[machine][1], eye.heard[machine][2], eye.heard[machine][3] });
    }
    try expect(report.in_sync);
    try expectEqual(@as(u64, ticks), report.replay_ticks_compared);
    for (report.peers) |peer| try expectEqual(@as(u64, 0), peer.entries_mismatched);

    for (1..heroes) |hero| {
        const truth = &eye.looks[0][hero];
        for (0..machines) |machine| {
            const seen = &eye.looks[machine][hero];
            try expectEqual(@as(u32, 1), seen.falls);
            try expect(seen.lay.?.from(&truth.lay.?) < 0.005);
            try expectEqual(State.animated, seen.state);
            // A shot that throws it moves an arm this far in the tick it is
            // hit; nothing after that is as fast, on any machine.
            try expect(seen.going.fastest < 0.24);
            // The shot itself is a jump of 0.05 m on the host. An arm a machine
            // fills in by itself is kicked as hard when the body lands on it.
            if (machine > 0) try expect(seen.going.jump < 0.06);
        }
        // Their own player stands when the host's does: it moves by what they
        // press from then on. The others are seen as late as all else is.
        const own = eye.looks[hero][hero].stood_at;
        try expect(@max(own, truth.stood_at) - @min(own, truth.stood_at) <= 4);
    }
    try expectEqual(@as(u32, 0), eye.looks[1][0].falls + eye.looks[2][0].falls);
    // Each hears of its own once, the way the host's scripts do; the light push
    // on the third one knocks nobody over.
    try expectEqual([_]u32{ 2, 2, 2, 1 }, eye.heard[0]);
    try expectEqual([_]u32{ 1, 1, 1, 0 }, eye.heard[1]);
    try expectEqual([_]u32{ 1, 1, 1, 1 }, eye.heard[2]);
}

// ─── What it costs ──────────────────────────────────────────────────────────

/// What the records of one character weigh in each part of its fall.
const Scale = struct {
    const Phase = enum { stands, falls, lies, rises };
    const Kept = struct { record: replication.Record, phase: Phase };
    /// How many snapshots ago the last one was that a client said it has: the
    /// way there and back at 150 ms.
    const behind = 10;

    fields: []const u8,
    layout: ?replication.Layout = null,
    records: [behind + 1]?Kept = @splat(null),
    taken: usize = 0,
    /// While the last one a client has is of the same part of the fall.
    bits: std.EnumArray(Phase, u64) = .initFill(0),
    snapshots: std.EnumArray(Phase, u32) = .initFill(0),
    /// From the shot until a client has it standing.
    fall_bits: u64 = 0,
    failed: ?anyerror = null,

    fn deinit(self: *Scale) void {
        for (&self.records) |*kept| if (kept.*) |*held| held.record.deinit(allocator);
        if (self.layout) |*layout| layout.deinit(allocator);
    }

    /// Nobody walks.
    fn drive(_: *anyopaque, _: u8, _: u64, _: *Session) ?InputFrame {
        return .{};
    }

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, _: *Driver) void {
        const self: *Scale = @ptrCast(@alignCast(ctx));
        if (slot != 1 or tick % 2 != 0) return;
        self.weigh(tick, session) catch |err| {
            self.failed = err;
        };
    }

    fn weigh(self: *Scale, tick: u64, session: *Session) !void {
        const model = session.findEntityByName("Model2") orelse return error.NoSuchCharacter;
        const ragdoll = session.world.getComponent(model, components.Ragdoll).?;
        const phase: Phase = switch (ragdoll.state) {
            .animated => .stands,
            .limp => if (ragdoll.settled) .lies else .falls,
            .getting_up => .rises,
        };
        if (self.layout == null) {
            if (std.mem.eql(u8, self.fields, everything)) try holdOn(session, model, 10);
            var replicated = components.Replicated{ .velocity = false };
            replicated.setFields(self.fields);
            self.layout = try replication.buildLayout(allocator, &session.registry, &replicated, null);
        }
        const layout = &self.layout.?;
        var now = try replication.capture(allocator, layout, &session.world, model, .{ 0, 0, 0 }, .{});
        errdefer now.deinit(allocator);
        const slot = self.taken % self.records.len;
        if (self.records[slot]) |*oldest| {
            var buffer: [4096]u8 = undefined;
            var writer = quantize.BitWriter.init(&buffer);
            if (!now.eql(&oldest.record)) replication.encode(&writer, layout, &now, &oldest.record);
            // It stands until it is shot, but for the first second: it lands
            // then, and its hands go to what they hold.
            if (phase == oldest.phase and (phase != .stands or (tick > 60 and self.fall_bits == 0))) {
                self.bits.getPtr(phase).* += writer.bit;
                self.snapshots.getPtr(phase).* += 1;
            }
            if (phase != .stands or oldest.phase != .stands) self.fall_bits += writer.bit;
            oldest.record.deinit(allocator);
        }
        self.records[slot] = .{ .record = now, .phase = phase };
        self.taken += 1;
    }

    /// Bytes a second to each client, at the thirty snapshots a second it gets.
    fn bytesPerSecond(self: *const Scale, phase: Phase) f32 {
        const count = self.snapshots.get(phase);
        return if (count == 0) 0 else @as(f32, @floatFromInt(self.bits.get(phase))) / 8 / @as(f32, @floatFromInt(count)) * 30;
    }
};

// What docs/NETWORKING.md → "Characters that fall" says it costs.
test "a fall is two kilobytes a second while it lasts, and one that lies or stands costs nothing" {
    var project = try createProject(judge_script);
    defer project.deinit();
    var weights: [3][4]f32 = undefined;
    var falls: [3]u64 = undefined;
    for (&weights, &falls, [_][]const u8{ "Animator, Ragdoll", "Animator", everything }) |*each, *in_all, fields| {
        var scale = Scale{ .fields = fields };
        defer scale.deinit();
        var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
            .model = .state_sync,
            .peers = 2,
            .players = heroes,
            .ticks = 420,
            .seed = 91,
            .drive = .{ .ctx = &scale, .call = Scale.drive },
            .watch = .{ .ctx = &scale, .call = Scale.watch },
        });
        defer report.deinit(allocator);
        if (scale.failed) |err| return err;
        for (each, std.enums.values(Scale.Phase)) |*rate, phase| rate.* = scale.bytesPerSecond(phase);
        in_all.* = scale.fall_bits / 8;
        std.debug.print("\n[weight] {s}: {d:.0} bytes a second standing, {d:.0} falling, {d:.0} lying, {d:.0} getting up; {d} bytes from the shot until it stands", .{ fields, each[0], each[1], each[2], each[3], in_all.* });
    }
    std.debug.print("\n", .{});
    const standing, const falling, const lying, const rising = weights[0];
    try expect(standing < weights[1][0] + 5);
    try expect(falling > 0 and falling < 2200);
    try expectEqual(@as(f32, 0), lying);
    try expect(rising < 900);
    try expect(falls[0] < 8000);
    // Its hands held to something and its fingers bent cost a bit a snapshot
    // each while they stay as they are.
    try expect(weights[2][0] < standing + 10);
    try expectEqual(@as(f32, 0), weights[2][2]);
}

// ─── Who comes late ─────────────────────────────────────────────────────────

test "one that joins while a character falls, lies or gets up finds it there" {
    var project = try createProject(judge_script);
    defer project.deinit();
    for ([_]usize{ 128, 185, 235, 285 }, [_]State{ .limp, .limp, .limp, .getting_up }) |runs, wanted| {
        const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 60, .jitter_ms = 10, .loss_percent = 5 }, 33);
        defer network.destroy();
        const host = try openPlaying(project.root);
        defer host.deinit();
        host.net_live = try live_mod.Live.host(allocator, std.testing.io, host, network.transport(0), null, .{ .model = .state_sync, .expected_players = 1, .max_players = 4 });
        var eye = Eye{};
        defer eye.deinit();
        var client: ?*Session = null;
        defer if (client) |late| late.deinit();
        var first: ?struct { tick: usize, state: State } = null;
        for (0..620) |tick| {
            if (tick == runs) {
                client = try openPlaying(project.root);
                client.?.net_live = try live_mod.Live.join(allocator, std.testing.io, client.?, network.transport(1), null, .{ .hub = 0 }, .{ .model = .state_sync });
            }
            _ = host.advance(1.0 / 60.0);
            if (client) |late| _ = late.advance(1.0 / 60.0);
            network.advanceMicros(16_667);
            try eye.look(0, tick, host);
            const late = client orelse continue;
            if (!late.net_live.?.isRunning()) continue;
            try eye.look(1, tick, late);
            if (first == null) {
                const model = late.findEntityByName("Model2").?;
                const ragdoll = late.world.getComponent(model, components.Ragdoll).?;
                if (ragdoll.state != .animated) first = .{ .tick = tick, .state = ragdoll.state };
                eye.looks[1][1].going.fastest = 0;
            }
        }
        const seen = &eye.looks[1][1];
        const truth = &eye.looks[0][1];
        const lay = if (seen.lay != null and truth.lay != null) seen.lay.?.from(&truth.lay.?) else -1;
        const found = first orelse return error.TestUnexpectedResult;
        std.debug.print("\n[late] joins at {d}: first seen in tick {d} ({s}), lies {d:.4} m from where it lay on the host, then goes at most {d:.3} m a tick (tick {d}); hears fell {d}, settled {d}, up {d}; stands {d} (host {d})", .{ runs, found.tick, @tagName(found.state), lay, seen.going.fastest, seen.going.fastest_at, eye.heard[1][0], eye.heard[1][1], eye.heard[1][2], seen.stood_at, truth.stood_at });
        try expectEqual(wanted, found.state);
        try expectEqual(State.animated, seen.state);
        // It never saw it stand before it fell.
        try expectEqual(@as(u32, 0), eye.heard[1][0]);
        try expectEqual(@as(u32, 1), eye.heard[1][2]);
        if (wanted == .limp) try expect(lay >= 0 and lay < 0.005);
        try expect(seen.going.fastest < 0.24);
    }
    std.debug.print("\n", .{});
}

/// All that is sent of a character that reaches, has bones turned by hand and
/// falls.
const everything = "Animator, LimbIk, PosedBones, Ragdoll";

/// Give `model` two hands that hold on in front of it and `fingers` bones of
/// them turned by hand. Where it walks, they don't pull its body after them.
fn holdOn(session: *Session, model: u32, fingers: usize) !void {
    var limbs = components.LimbIk{ .body_reach = 0 };
    const at = session.world.getComponent(session.world.getParent(model).?, components.Transform).?.position;
    for ([_][]const u8{ "LeftHand", "RightHand" }, [_]f32{ 0.2, -0.2 }) |hand, across| {
        const limb = limbs.add(hand, hand).?;
        limb.mode = .reach;
        limb.target = at + math.vec3(across, 0.3, 0.35);
        limb.setFingers("");
    }
    try session.world.setComponent(model, components.LimbIk, limbs);
    var posed = components.PosedBones{};
    var bent: usize = 0;
    for ([_][]const u8{ "Left", "Right" }) |side| for ([_][]const u8{ "Index", "Middle", "Ring", "Pinky", "Thumb" }) |finger| for (1..4) |joint| {
        if (bent == fingers) break;
        var name: [32]u8 = undefined;
        try posed.set(try std.fmt.bufPrint(&name, "{s}{s}{d}", .{ side, finger, joint }), .{ .turn = .{ 7.25, @floatFromInt(bent), 35.5 } }, 0);
        bent += 1;
    };
    try session.world.setComponent(model, components.PosedBones, posed);
}

/// The same with as many limbs and bones as there may be.
fn holdOnWithAll(session: *Session, model: u32) !void {
    try holdOn(session, model, 30);
    const limbs = session.world.getComponentMut(model, components.LimbIk).?;
    limbs.limbs[0].setFingers("LeftIndex1, LeftMiddle1, LeftRing1, LeftPinky1, LeftThumb1");
    limbs.limbs[1].setFingers("RightIndex1, RightMiddle1, RightRing1, RightPinky1, RightThumb1");
    for ([_][]const u8{ "LeftForearm", "RightForearm", "LeftShin", "RightShin", "LeftFoot", "RightFoot" }, 1..) |bone, number| {
        const limb = limbs.add(bone, bone).?;
        limb.mode = .reach;
        limb.bends = 1;
        limb.target = limbs.limbs[0].target - math.vec3(0.1, 0.2, 0.3) * math.splat3(@floatFromInt(number));
    }
    const posed = session.world.getComponentMut(model, components.PosedBones).?;
    for ([_][]const u8{ "Neck", "Spine" }) |bone| try posed.set(bone, .{ .turn = .{ 12.5, -8.75, 4.5 } }, 0);
}

/// The bytes in which a machine that knows nothing of `model` hears all of it.
fn firstWords(session: *Session, model: u32) !usize {
    const replicated = session.world.getComponent(model, components.Replicated).?;
    var layout = try replication.buildLayout(allocator, &session.registry, replicated, null);
    defer layout.deinit(allocator);
    var nothing = try replication.defaultRecord(allocator, &layout);
    defer nothing.deinit(allocator);
    var all = try replication.capture(allocator, &layout, &session.world, model, null, .{});
    defer all.deinit(allocator);
    var buffer: [4096]u8 = undefined;
    var writer = quantize.BitWriter.init(&buffer);
    replication.encode(&writer, &layout, &all, &nothing);
    return writer.byteLen();
}

/// Whether `copy` has the limbs and the bones that `model` has.
fn hasAllOf(copy: *Session, host: *Session, name: []const u8) bool {
    const there = host.findEntityByName(name).?;
    const here = copy.findEntityByName(name).?;
    const held = host.world.getComponent(there, components.LimbIk).?.list();
    const limbs = (copy.world.getComponent(here, components.LimbIk) orelse return false).list();
    if (limbs.len != held.len) return false;
    for (held, limbs) |*limb, *shown| {
        if (!std.mem.eql(u8, limb.getBone(), shown.getBone()) or !std.mem.eql(u8, limb.getFingers(), shown.getFingers())) return false;
    }
    const turned = host.world.getComponent(there, components.PosedBones).?.list();
    const bones = (copy.world.getComponent(here, components.PosedBones) orelse return false).list();
    if (bones.len != turned.len) return false;
    for (turned, bones) |*bone, *shown| {
        if (!std.mem.eql(u8, bone.getBone(), shown.getBone()) or @abs(bone.turn[1] - shown.turn[1]) > 1e-3) return false;
    }
    return true;
}

test "one that joins late has all of its own character and of another's, more than a message holds of each" {
    var project = try createProject(judge_script);
    defer project.deinit();
    const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 60, .jitter_ms = 10, .loss_percent = 5 }, 33);
    defer network.destroy();
    const host = try openPlaying(project.root);
    defer host.deinit();
    const names = [_][]const u8{ "Model2", "Model3" };
    for (names) |name| host.world.getComponentMut(host.findEntityByName(name).?, components.Replicated).?.setFields(everything);
    // And one of which nothing can be sent, which costs the others nothing.
    host.world.getComponentMut(host.findEntityByName("Model1").?, components.Replicated).?.setFields("Animator, Wings");
    host.net_live = try live_mod.Live.host(allocator, std.testing.io, host, network.transport(0), null, .{ .model = .state_sync, .expected_players = 1, .max_players = 4 });
    const joins = 200;
    var client: ?*Session = null;
    defer if (client) |late| late.deinit();
    var whole: [names.len]?usize = @splat(null);
    for (0..310) |tick| {
        if (tick == 100) for (names) |name| try holdOnWithAll(host, host.findEntityByName(name).?);
        if (tick == joins) {
            for (names) |name| try expect(try firstWords(host, host.findEntityByName(name).?) > channel_mod.max_message_len);
            const late = try openPlaying(project.root);
            client = late;
            for (names) |name| late.world.getComponentMut(late.findEntityByName(name).?, components.Replicated).?.setFields(everything);
            late.net_live = try live_mod.Live.join(allocator, std.testing.io, late, network.transport(1), null, .{ .hub = 0 }, .{ .model = .state_sync });
        }
        _ = host.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
        const late = client orelse continue;
        _ = late.advance(1.0 / 60.0);
        for (names, &whole) |name, *when| {
            if (when.* == null and hasAllOf(late, host, name)) when.* = tick;
        }
    }
    const late = client.?;
    try expect(late.net_live.?.isRunning());
    for (names, whole) |name, when| {
        const model = host.findEntityByName(name).?;
        std.debug.print("\n[late] {s}: {d} bytes, where a message holds {d}; all of it is there {?d} ticks after the join", .{ name, try firstWords(host, model), channel_mod.max_message_len, if (when) |tick| tick - joins else null });
        try expect(when != null and hasAllOf(late, host, name));
        try expect(late.world.getComponent(late.findEntityByName(name).?, components.Ragdoll).?.state != .animated);
    }
    std.debug.print("\n", .{});
    try expectEqual(@as(usize, 1), host.net_live.?.driver.?.syncHost().?.unsent.count());
}

// ─── Who has left ───────────────────────────────────────────────────────────

test "a character falls and gets up by this game's own word once the match is over" {
    for ([_][]const u8{ judge_script, "" }) |judge| {
        const falls = judge.len > 0;
        errdefer std.debug.print("\nthe match is left while it {s}\n", .{if (falls) "falls" else "stands"});
        var project = try createProject(judge);
        defer project.deinit();
        const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 30 }, 7);
        defer network.destroy();
        const host = try openPlaying(project.root);
        defer host.deinit();
        host.net_live = try live_mod.Live.host(allocator, std.testing.io, host, network.transport(0), null, .{ .model = .state_sync, .expected_players = 1, .max_players = 4 });
        const client = try openPlaying(project.root);
        defer client.deinit();
        client.net_live = try live_mod.Live.join(allocator, std.testing.io, client, network.transport(1), null, .{ .hub = 0 }, .{ .model = .state_sync });
        for (0..150) |_| {
            _ = host.advance(1.0 / 60.0);
            _ = client.advance(1.0 / 60.0);
            network.advanceMicros(16_667);
        }
        try expect(client.net_live.?.isRunning());
        const model = client.findEntityByName("Model2").?;
        try expectEqual(if (falls) State.limp else .animated, client.world.getComponent(model, components.Ragdoll).?.state);
        net_ops.leave(client);
        try expect(client.net_live == null);
        if (falls) {
            // It lands, lies for a while and gets up, as in any game.
            for (0..420) |_| _ = client.advance(1.0 / 60.0);
            try expectEqual(State.animated, client.world.getComponent(model, components.Ragdoll).?.state);
        }
        const character = ragdoll_control.of(&client.world, &client.animation_library, model).?;
        try expect(ragdoll_control.fall(&client.world, client.physics.?, &character, null));
        for (0..30) |_| _ = client.advance(1.0 / 60.0);
        try expectEqual(State.limp, client.world.getComponent(model, components.Ragdoll).?.state);
    }
}

fn openPlaying(root: []const u8) !*Session {
    const session = try Session.open(allocator, std.testing.io, root);
    errdefer session.deinit();
    try session.loadDefaultScene();
    try session.ops().setPlayState(.playing);
    return session;
}
