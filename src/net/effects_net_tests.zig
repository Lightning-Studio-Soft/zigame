//! Effects online (docs/EFFECTS.md -> "Online"), in whole matches at 150 ms
//! with loss. With rollbacks: a game that asks what plays stays one match,
//! nothing burns on that nobody lit, and every blast is there once and heard
//! once on both machines. Where the host decides: every hit is shown to
//! everybody, one who joins late finds the fire burning and the blast half
//! over, and what each way of sending an effect costs. In lockstep: a match
//! stays one match while one peer draws its effects another way.
const std = @import("std");
const live_mod = @import("live.zig");
const sim_harness = @import("sim_harness.zig");
const sim_network = @import("sim_network.zig");
const state_snapshot = @import("state_snapshot.zig");
const sync_project = @import("state_sync_test_project.zig");
const test_project = @import("test_project.zig");
const driver_mod = @import("driver.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const events = @import("../harness/events.zig");

const Live = live_mod.Live;
const Session = ops_mod.Session;
const Effect = components.Effect;
const testing = std.testing;
const allocator = testing.allocator;

/// Gate 21's wire.
const conditions = sim_network.Conditions{ .latency_ms = 150, .jitter_ms = 20, .loss_percent = 5 };

fn frames(network: *sim_network.SimNetwork, sessions: []const *Session, count: usize) void {
    for (0..count) |_| {
        for (sessions) |session| _ = session.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
}

fn playing(root: []const u8) !*Session {
    const session = try Session.open(allocator, testing.io, root);
    errdefer session.deinit();
    try session.loadDefaultScene();
    try session.ops().setPlayState(.playing);
    return session;
}

fn effectOf(session: *Session, name: []const u8) !*Effect {
    const entity = session.findEntityByName(name) orelse return error.NoSuchEntity;
    return session.world.getComponentMut(entity, Effect) orelse error.NoEffect;
}

/// How long the effect of `name` has played for whoever looks at `session`;
/// null when none plays.
fn timeOf(session: *Session, name: []const u8) ?f32 {
    const entity = session.findEntityByName(name) orelse return null;
    const instance = session.effects.findOwned(entity) orelse return null;
    return if (instance.over) null else instance.time();
}

test "effects: online, a late joiner finds the fire burning and the blast half over, and sees what the host changes" {
    var project = try sync_project.createWith(.{ .players = 1, .crates = 0, .dropper = false, .extra = &.{
        .{ .name = "Torch", .json = "{\"Transform\":{\"position\":[2,0,0]},\"Effect\":{\"effect\":\"fire\"},\"Replicated\":{\"fields\":\"Effect\"}}" },
        .{ .name = "Barrel", .json = "{\"Transform\":{\"position\":[-2,0,0]},\"Effect\":{\"effect\":\"explosion\",\"playing\":false},\"Replicated\":{\"fields\":\"Effect\"}}" },
    } });
    defer project.deinit();
    const network = try sim_network.SimNetwork.create(allocator, 2, conditions, 7);
    defer network.destroy();
    const host = try playing(project.root);
    defer host.deinit();
    host.net_live = try Live.host(allocator, testing.io, host, network.transport(0), null, .{ .model = .state_sync, .expected_players = 1, .max_players = 4 });
    frames(network, &.{host}, 60);
    try testing.expect(timeOf(host, "Torch") != null and timeOf(host, "Barrel") == null);

    (try effectOf(host, "Barrel")).playing = true;
    frames(network, &.{host}, 6);
    const client = try playing(project.root);
    defer client.deinit();
    client.net_live = try Live.join(allocator, testing.io, client, network.transport(1), null, .{ .hub = 0 }, .{ .model = .state_sync });
    var waited: usize = 0;
    while (timeOf(client, "Barrel") == null and waited < 90) : (waited += 1) frames(network, &.{ host, client }, 1);
    const there = timeOf(host, "Barrel") orelse return error.BlastIsOver;
    const here = timeOf(client, "Barrel") orelse return error.NoBlast;
    std.debug.print("\neffects online: {d} frames after it joined a client has the blast, {d:.2} s old; the host's is {d:.2} s old\n", .{ waited, here, there });
    // A client draws the others a little in the past, never from the start.
    try testing.expect(here > 0.15 and here <= there + 0.02 and there - here < 0.5);
    errdefer std.debug.print("\nthe torch: {?d} s here, {?d} there; the blast: {?d} here, {?d} there\n", .{ timeOf(client, "Torch"), timeOf(host, "Torch"), timeOf(client, "Barrel"), timeOf(host, "Barrel") });
    try testing.expect(timeOf(client, "Torch") != null);

    const torch = try effectOf(host, "Torch");
    torch.size = 2;
    torch.color = .{ 0.2, 0.4, 1, 1 };
    frames(network, &.{ host, client }, 40);
    const seen = try effectOf(client, "Torch");
    try testing.expectApproxEqAbs(@as(f32, 2), seen.size, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 1), seen.color[2], 0.01);
    (try effectOf(host, "Torch")).playing = false;
    // The longest part of a blast is its smoke.
    for (0..100) |_| if (timeOf(host, "Barrel") != null) frames(network, &.{ host, client }, 10);
    frames(network, &.{ host, client }, 60);
    errdefer std.debug.print("\non the client the torch is {s}, the blast {s}\n", .{ if (seen.playing) "on" else "off", if ((effectOf(client, "Barrel") catch unreachable).playing) "on" else "off" });
    try testing.expect(!(try effectOf(client, "Torch")).playing);
    try testing.expect(!(try effectOf(client, "Barrel")).playing);
    try testing.expect(timeOf(client, "Barrel") == null);
}

/// Counts the sounds a session's effects start, whatever pushes them out of
/// the event trace.
const Ear = struct {
    heard: usize = 0,
    next: u64 = 0,

    fn listen(self: *Ear, session: *Session) void {
        var records: [64]events.Record = undefined;
        for (session.event_log.collect(.{ .kind = .audio_play }, &records)) |*one| self.heard += @intFromBool(one.seq >= self.next);
        self.next = session.event_log.total;
    }
};

/// What each peer of a match began and heard, and what the host sent.
const Told = struct {
    begun: [3]u64 = @splat(0),
    ears: [3]Ear = @splat(.{}),
    /// Props the client has moved by itself, near its own player.
    promotions: u64 = 0,
    bytes: f64 = 0,

    fn look(ctx: *anyopaque, slot: u8, _: u64, session: *Session, driver: *driver_mod.Driver) void {
        const self: *Told = @ptrCast(@alignCast(ctx));
        self.begun[slot] = session.effects.unscripted_starts;
        self.ears[slot].listen(session);
        switch (driver.which) {
            .state_sync => |*end| if (end.* == .client) {
                self.promotions = end.client.stats.promotions;
            },
            else => {},
        }
    }
};

const doors = 20;
const hit_seconds = 12;

/// On the host, every door is hit every 61 frames, so that hits fall on every
/// phase of the snapshots, and none in the last second.
const knock_script = std.fmt.comptimePrint(
    \\function on_start(self) self.state.n = 0 end
    \\function on_update(self, dt)
    \\  self.state.n = self.state.n + 1
    \\  if self.state.n > {d} then return end
    \\  for number, one in ipairs(zigame.world.find_with("Effect")) do
    \\    if (self.state.n + number * 7) % 61 == 0 then one:set("Effect", {{ playing = true, age = 0 }}) end
    \\  end
    \\end
, .{(hit_seconds - 1) * 60});

/// Seen for 0.7 s: over before the next hit.
const knock_effect =
    \\{"length": 0.4, "emitters": [{"name": "bits", "burst": 6, "life": 0.3}], "sounds": [{"name": "knock", "clip": "made:hit", "reach": 100}]}
;

/// A match of `seconds` where the host decides, with `count` doors whose
/// `effect` is sent as `fields` says and, with `hit`, is played by the host's
/// script alone.
fn matchOf(seconds: u32, comptime count: usize, effect: []const u8, fields: []const u8, hit: bool) !Told {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var extra: [count + 1]sync_project.Extra = undefined;
    for (extra[0..count], 0..) |*one, number| one.* = .{
        .name = try std.fmt.allocPrint(arena, "Door{d}", .{number}),
        .json = try std.fmt.allocPrint(arena, "{{\"Transform\":{{\"position\":[{d},0,3]}},\"Effect\":{{\"effect\":\"{s}\",\"playing\":{}}},\"Replicated\":{{\"fields\":\"{s}\"}}}}", .{ number, effect, !hit, fields }),
    };
    extra[count] = .{ .name = "Knock", .json = if (hit) "{\"Transform\":{},\"Script\":{\"path\":\"scripts/knock.lua\"}}" else "{\"Transform\":{}}" };
    return play(&.{ .players = 2, .crates = 0, .dropper = false, .extra = &extra, .files = &.{ .{ "scripts/knock.lua", knock_script }, .{ "effects/knock.effect.json", knock_effect } } }, seconds);
}

fn play(spec: *const sync_project.Spec, seconds: u32) !Told {
    var project = try sync_project.createWith(spec.*);
    defer project.deinit();
    var told: Told = .{};
    var report = try sim_harness.run(allocator, testing.io, project.root, .{ .model = .state_sync, .peers = 2, .conditions = conditions, .ticks = seconds * 60, .seed = 5, .watch = .{ .ctx = &told, .call = Told.look } });
    defer report.deinit(allocator);
    try testing.expect(report.refusal == null);
    told.bytes = report.host_bytes_per_second * @as(f64, @floatFromInt(seconds));
    return told;
}

test "effects: online, a fire that burns is sent once" {
    const nothing = [2]f64{ (try matchOf(5, 1, "fire", "Transform", false)).bytes, (try matchOf(10, 1, "fire", "Transform", false)).bytes };
    const fires = [2]f64{ (try matchOf(5, doors, "fire", "Effect", false)).bytes, (try matchOf(10, doors, "fire", "Effect", false)).bytes };
    const first = (fires[0] - nothing[0]) / doors;
    const later = (fires[1] - fires[0] - (nothing[1] - nothing[0])) / (doors * 5);
    std.debug.print("\neffects online, bytes the host sends a client at 150 ms with 5 % loss: a fire {d:.0} in all, then {d:.1} a second\n", .{ first, later });
    try testing.expect(first < 400 and later < 4);
}

test "effects: online, everybody sees and hears every hit the host decides, also while the last one's mark is there" {
    const nothing = (try matchOf(hit_seconds, doors, "knock", "Transform", true)).bytes;
    // The mark of the second stays for twelve seconds: it never goes off.
    for ([_][]const u8{ "knock", "hit_stone" }) |effect| {
        var bytes: [2]f64 = undefined;
        for ([_][]const u8{ "Effect.playing", "Effect" }, &bytes) |fields, *each| {
            const told = try matchOf(hit_seconds, doors, effect, fields, true);
            const hits = told.ears[1].heard;
            each.* = (told.bytes - nothing) / @as(f64, @floatFromInt(@max(hits, 1)));
            std.debug.print("\neffects online: `{s}` sent as `{s}`: the host began {d} and heard {d}, a client began {d} and heard {d}; {d:.0} bytes a hit\n", .{ effect, fields, told.begun[1], hits, told.begun[2], told.ears[2].heard, each.* });
            try testing.expect(hits >= doors * (hit_seconds - 2));
            try testing.expectEqual(hits, told.begun[1]);
            try testing.expectEqual(hits, told.ears[2].heard);
            try testing.expectEqual(hits, told.begun[2]);
        }
        try testing.expect(bytes[0] < 100);
        try testing.expect(bytes[1] > 3 * bytes[0]);
    }
}

test "effects: online, a hit on the crate beside a player is theirs to see like any other" {
    const told = try play(&.{
        .players = 2,
        .crates = 0,
        .dropper = false,
        .files = &.{
            .{ "scripts/knock.lua", knock_script },
            .{ "effects/knock.effect.json", knock_effect },
            // Everybody stands where they are.
            .{ "scripts/player.lua", "function on_update(self, dt) end\n" },
        },
        .extra = &.{
            // A metre from the client's own player: moved by the client itself.
            .{ .name = "Crate", .json = "{\"Transform\":{\"position\":[1,0.3,0]},\"RigidBody\":{\"motion\":\"dynamic\",\"mass\":1},\"Collider\":{\"shape\":\"box\",\"size\":[0.3,0.3,0.3]},\"Effect\":{\"effect\":\"knock\",\"playing\":false},\"Replicated\":{\"fields\":\"Transform, Effect.playing\"}}" },
            .{ .name = "Knock", .json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/knock.lua\"}}" },
        },
    }, hit_seconds);
    try testing.expect(told.promotions > 0);
    try testing.expect(told.ears[1].heard >= hit_seconds - 2);
    try testing.expectEqual(told.ears[1].heard, told.ears[2].heard);
    try testing.expectEqual(told.begun[1], told.begun[2]);
}

test "effects: online, what the host makes plays for everybody, and a hit on it a moment later is another one" {
    // Hit again a third of a second after it came, while its first mark is there.
    const script =
        \\function on_start(self) self.state.n = 0 end
        \\function on_update(self, dt)
        \\  local state = self.state
        \\  state.n = state.n + 1
        \\  local beat = state.n % 90
        \\  if beat == 20 and state.bolt then
        \\    zigame.world.destroy(state.bolt)
        \\    state.bolt = nil
        \\  elseif beat == 30 and state.n < 600 then
        \\    state.bolt = zigame.world.spawn("Bolt")
        \\    state.bolt:add("Transform", { position = { x = 0, y = 1, z = 2 } })
        \\    state.bolt:add("Effect", { effect = "knock" })
        \\    state.bolt:add("Replicated", { fields = "Effect.playing" })
        \\  elseif beat == 50 and state.bolt then
        \\    state.bolt:set("Effect", { playing = true, age = 0 })
        \\  end
        \\end
    ;
    const told = try play(&.{
        .players = 2,
        .crates = 0,
        .dropper = false,
        .files = &.{ .{ "scripts/bolts.lua", script }, .{ "effects/knock.effect.json", knock_effect } },
        .extra = &.{.{ .name = "Bolts", .json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/bolts.lua\"}}" }},
    }, hit_seconds);
    std.debug.print("\neffects online: seven that come and are hit: the host began {d} and heard {d}, a client began {d} and heard {d}\n", .{ told.begun[1], told.ears[1].heard, told.begun[2], told.ears[2].heard });
    try testing.expectEqual(@as(u64, 14), told.begun[1]);
    try testing.expectEqual(@as(usize, 14), told.ears[1].heard);
    try testing.expectEqual(told.begun[1], told.begun[2]);
    try testing.expectEqual(told.ears[1].heard, told.ears[2].heard);
}

test "effects: online, a match with rollbacks stays one match while its game asks what plays" {
    // All a script can be told by an effect says where its player goes.
    const script =
        \\function on_start(self) self.state.slot = self:get("PlayerSlot").slot end
        \\function on_update(self, dt)
        \\  local input = zigame.input.player(self.state.slot)
        \\  local state, effects = self.state, zigame.effects
        \\  local at = self:get("Transform").position
        \\  at.x = at.x + input.axis("Horizontal") * 3 * dt
        \\  if input.pressed("jump") then state.spell = effects.play("spell", { at = { at.x, 1, 0 } }) end
        \\  if input.pressed("fire") then
        \\    if state.aura and effects.stop(state.aura, state.slot == 2) then
        \\      at.z = at.z + 0.1
        \\      state.aura = nil
        \\    else
        \\      state.aura = effects.play("aura", self)
        \\    end
        \\  end
        \\  if state.aura and effects.set(state.aura, "speed", 1 + math.abs(at.x) % 1) then at.z = at.z - 0.01 end
        \\  if state.spell and effects.playing(state.spell) then at.y = at.y + 0.01 end
        \\  at.z = at.z + 0.001 * effects.count()
        \\  self:set("Transform", { position = at })
        \\end
    ;
    var project = try test_project.create();
    defer project.deinit();
    try test_project.writeFile(project.root, "scripts/player.lua", script);
    try test_project.writeFile(project.root, "effects/spell.effect.json", "{\"length\": 0.2, \"emitters\": [{\"name\": \"bits\", \"burst\": 8, \"life\": 0.1}]}");
    try test_project.writeFile(project.root, "effects/aura.effect.json", "{\"length\": 1, \"loop\": true, \"emitters\": [{\"name\": \"motes\", \"rate\": 10, \"life\": 0.3}]}");
    var report = try sim_harness.run(allocator, testing.io, project.root, .{ .model = .rollback, .peers = 2, .conditions = conditions, .ticks = 1200, .seed = 11, .digest_interval = 10 });
    defer report.deinit(allocator);
    const rollbacks = report.peers[0].rollbacks + report.peers[1].rollbacks;
    std.debug.print("\neffects online: a match with {d} rollbacks, {d} digests compared, parted at tick {?d}\n", .{ rollbacks, report.digests_compared, if (report.desync) |found| found.tick else null });
    try testing.expect(report.refusal == null and report.desync == null and report.in_sync);
    try testing.expect(rollbacks > 20 and report.digests_compared > 50);
}

/// Two people in a match with rollbacks, each on a screen of their own.
const Screens = struct {
    project: test_project.Created,
    network: *sim_network.SimNetwork,
    sessions: [2]*Session,
    ears: [2]Ear = @splat(.{}),
    now_us: f64 = 0,
    next_us: [2]f64 = @splat(0),

    fn init(script: []const u8, effect: []const u8, text: []const u8) !Screens {
        var project = try test_project.create();
        errdefer project.deinit();
        try test_project.writeFile(project.root, "scripts/player.lua", script);
        try test_project.writeFile(project.root, effect, text);
        try test_project.writeFile(project.root, "project.json", "{\"name\":\"netgame\",\"engine\":\"0.1.0\",\"default_scene\":\"scenes/main.json\",\"input\":{\"jump\":{\"keys\":[\"Space\"]}}}");
        const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 70, .jitter_ms = 15, .loss_percent = 5 }, 4);
        errdefer network.destroy();
        const options = live_mod.Options{ .model = .rollback, .expected_players = 2, .digest_interval = 30 };
        const host = try playing(project.root);
        errdefer host.deinit();
        const guest = try playing(project.root);
        errdefer guest.deinit();
        host.net_live = try Live.host(allocator, testing.io, host, network.transport(0), null, options);
        guest.net_live = try Live.join(allocator, testing.io, guest, network.transport(1), null, .{ .hub = 0 }, options);
        return .{ .project = project, .network = network, .sessions = .{ host, guest } };
    }

    fn deinit(self: *Screens) void {
        for (self.sessions) |session| session.deinit();
        self.network.destroy();
        self.project.deinit();
    }

    /// `seconds` on two screens of `rates` pictures a second, each player's
    /// Space down or up.
    fn run(self: *Screens, rates: [2]f64, seconds: f64, down: [2]bool) !void {
        const until = self.now_us + seconds * std.time.us_per_s;
        while (true) {
            const which: usize = if (self.next_us[0] <= self.next_us[1]) 0 else 1;
            if (self.next_us[which] >= until) break;
            self.moveTo(self.next_us[which]);
            try self.sessions[which].scriptInput().?.setKey("Space", down[which]);
            _ = self.sessions[which].advance(1.0 / rates[which]);
            self.ears[which].listen(self.sessions[which]);
            self.next_us[which] += std.time.us_per_s / rates[which];
        }
        self.moveTo(until);
    }

    fn moveTo(self: *Screens, us: f64) void {
        self.network.advanceMicros(@as(u64, @trunc(us)) - @as(u64, @trunc(self.now_us)));
        self.now_us = us;
    }

    /// Both press and let go as they like for a while, and then no more.
    fn playAbout(self: *Screens, rates: [2]f64, presses: usize) !void {
        try self.run(rates, 1.5, .{ false, false });
        for (self.sessions) |session| try testing.expect(session.net_live.?.isRunning());
        var dice = std.Random.DefaultPrng.init(5);
        const random = dice.random();
        for (0..presses) |_| {
            const down = [2]bool{ random.boolean(), random.boolean() };
            try self.run(rates, 0.03 + random.float(f64) * 0.15, down);
        }
        try self.run(rates, 2.5, .{ false, false });
        const status = try self.sessions[1].net_live.?.status(allocator);
        defer Session.freeNetStatus(allocator, status);
        try testing.expect(status.resimulated > 10 and status.desync_tick == null);
    }

    fn placeOf(self: *Screens, on: usize, name: []const u8) [4]f32 {
        const session = self.sessions[on];
        return session.world.getComponent(session.findEntityByName(name).?, components.Transform).?.position;
    }
};

/// Pictures a second on the two screens: with more than sixty there are some
/// between two ticks, so that two inputs come and no new frame.
const screen_rates = [_][2]f64{ .{ 60, 60 }, .{ 144, 144 }, .{ 60, 240 } };

test "effects: online, in a match with rollbacks nothing burns on when nobody casts" {
    // While the button is down the aura is lit anew every third frame.
    const script =
        \\function on_start(self)
        \\  self.state.slot = self:get("PlayerSlot").slot
        \\  self.state.held = 0
        \\end
        \\function on_update(self, dt)
        \\  local state = self.state
        \\  state.held = zigame.input.player(state.slot).action("jump") and state.held + 1 or 0
        \\  if state.aura and state.held % 3 ~= 2 then
        \\    zigame.effects.stop(state.aura, true)
        \\    state.aura = nil
        \\  end
        \\  if state.held % 3 == 1 then state.aura = zigame.effects.play("aura", self) end
        \\end
    ;
    const aura = "{\"length\": 1, \"loop\": true, \"emitters\": [{\"name\": \"motes\", \"rate\": 10, \"life\": 1}]}";
    for (screen_rates) |rates| {
        var match = try Screens.init(script, "effects/aura.effect.json", aura);
        defer match.deinit();
        try match.playAbout(rates, 60);
        for (match.sessions, 1..) |session, machine| {
            errdefer std.debug.print("\neffects online: at {d} and {d} pictures a second {d} auras burn on on machine {d}\n", .{ rates[0], rates[1], session.effects.count(), machine });
            try testing.expectEqual(@as(u32, 0), session.effects.count());
        }
    }
}

test "effects: online, in a match with rollbacks every bolt has one blast, heard once, on both machines" {
    // How high a player stands counts the bolts they threw.
    const script =
        \\function on_start(self) self.state.slot = self:get("PlayerSlot").slot end
        \\function on_update(self, dt)
        \\  if not zigame.input.player(self.state.slot).pressed("jump") then return end
        \\  local at = self:get("Transform").position
        \\  self:set("Transform", { position = { at.x, at.y + 1, at.z } })
        \\  local bolt = zigame.world.spawn("Bolt")
        \\  bolt:add("Transform", { position = { at.x, 0, 0 } })
        \\  bolt:add("Effect", { effect = "blast" })
        \\end
    ;
    const blast = "{\"length\": 0.5, \"emitters\": [{\"name\": \"bits\", \"burst\": 10, \"life\": 0.5}], \"sounds\": [{\"name\": \"boom\", \"clip\": \"made:hit\", \"reach\": 100}]}";
    for (screen_rates) |rates| {
        var match = try Screens.init(script, "effects/blast.effect.json", blast);
        defer match.deinit();
        try match.playAbout(rates, 60);
        for (match.sessions, 0..) |session, on| {
            const thrown: usize = @intFromFloat(@round(match.placeOf(on, "One")[1] + match.placeOf(on, "Two")[1]));
            var records: [events.default_capacity]events.Record = undefined;
            const shown = session.event_log.collect(.{ .kind = .effect }, &records).len;
            const heard = match.ears[on].heard;
            errdefer std.debug.print("\neffects online: at {d} and {d} pictures a second, machine {d}: {d} bolts, {d} blasts begun, {d} heard\n", .{ rates[0], rates[1], on + 1, thrown, shown, heard });
            try testing.expect(thrown > 15);
            // A key somebody was taken to hold down throws one that never was.
            try testing.expect(heard >= thrown and shown >= thrown);
            try testing.expect(heard <= thrown + thrown / 10 and shown <= thrown + thrown / 10);
        }
    }
}

/// The second peer draws the simple way, and as if its card were slow.
fn otherWay(_: *anyopaque, slot: u8, _: u64, session: *Session, _: *driver_mod.Driver) void {
    if (slot == 1) return;
    session.effects.simple = true;
    session.effects.budget_ms = 0.1;
}

test "effects: online, a match in lockstep stays one match while one peer draws its effects another way" {
    var project = try sync_project.createWith(.{ .crates = 0, .dropper = false, .files = &.{.{ "scripts/knock.lua", knock_script }}, .extra = &.{
        .{ .name = "Torch", .json = "{\"Transform\":{\"position\":[2,0,0]},\"Effect\":{\"effect\":\"fire\"}}" },
        .{ .name = "Barrel", .json = "{\"Transform\":{\"position\":[-2,0,0]},\"Effect\":{\"effect\":\"hit_stone\",\"playing\":false}}" },
        .{ .name = "Knock", .json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/knock.lua\"}}" },
    } });
    defer project.deinit();
    var nothing: u8 = 0;
    var report = try sim_harness.run(allocator, testing.io, project.root, .{ .model = .lockstep, .peers = 2, .conditions = conditions, .ticks = 400, .seed = 3, .digest_interval = 20, .watch = .{ .ctx = &nothing, .call = otherWay } });
    defer report.deinit(allocator);
    try testing.expect(report.refusal == null and report.desync == null and report.in_sync);
    try testing.expect(report.digests_compared > 10);
}

test "effects: online, a rollback leaves a fire's hum alone, and a script's sounds are numbered as where nobody hears it" {
    var project = try sync_project.createWith(.{ .crates = 0, .dropper = false });
    defer project.deinit();
    const session = try playing(project.root);
    defer session.deinit();
    try state_snapshot.begin(session);
    const mixer = session.audio.?;
    const numbered = mixer.next_handle;
    _ = session.effects.play(&.{ .name = "torch" }) orelse return error.NothingPlays;
    try session.ops().step(10);
    try testing.expectEqual(@as(usize, 1), mixer.one_shots.items.len);
    const hum = mixer.one_shots.items[0].id;
    try testing.expectEqual(numbered, mixer.next_handle);

    const before = try state_snapshot.StateSnapshot.capture(allocator, session);
    defer before.destroy(session);
    try session.ops().step(10);
    try before.restore(session);
    try session.ops().step(20);
    try testing.expectEqual(@as(usize, 1), mixer.one_shots.items.len);
    try testing.expectEqual(hum, mixer.one_shots.items[0].id);
    try testing.expectEqual(numbered, mixer.next_handle);
    try testing.expect(session.effects.playing(session.effects.instances.items[0].handle));
}
