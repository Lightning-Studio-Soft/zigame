//! What a client has of the host's world, as the person at it sees it: a host
//! and one client over a network that delays and loses. Every test changes the
//! host's world and looks at the client's (`client_roster.zig`).
const std = @import("std");
const actions = @import("actions.zig");
const client_roster = @import("client_roster.zig");
const description = @import("description.zig");
const live_mod = @import("live.zig");
const roster = @import("roster.zig");
const sim_network = @import("sim_network.zig");
const channel = @import("channel.zig");
const transport_mod = @import("transport.zig");
const sync_project = @import("state_sync_test_project.zig");
const test_match = @import("test_match.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const field_access = @import("../ecs/field_access.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const world_matrices = @import("../scene/world_matrices.zig");

const Entity = world_mod.Entity;
const Live = live_mod.Live;
const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Two players who stand still, slot 1 the host's and slot 2, at the origin,
/// the client's.
const Pair = struct {
    made: sync_project.Created,
    network: *sim_network.SimNetwork,
    host: *Session,
    client: ?*Session = null,

    fn begin(extra: []const sync_project.Extra) !Pair {
        var made = try sync_project.createWith(.{
            .players = 2,
            .crates = 0,
            .dropper = false,
            .extra = extra,
            .files = &.{.{ "scripts/player.lua", "function on_update() end" }},
        });
        errdefer made.deinit();
        const network = try sim_network.SimNetwork.create(allocator, 2, .{ .latency_ms = 60, .jitter_ms = 10, .loss_percent = 2 }, 5);
        errdefer network.destroy();
        const host = try open(made.root);
        errdefer host.deinit();
        host.net_live = try Live.host(allocator, std.testing.io, host, network.transport(0), null, .{ .model = .state_sync, .expected_players = 1, .max_players = 4 });
        var self = Pair{ .made = made, .network = network, .host = host };
        self.run(10);
        return self;
    }

    fn open(root: []const u8) !*Session {
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        try session.ops().setPlayState(.playing);
        return session;
    }

    /// The client comes, and gets its picture.
    fn join(self: *Pair) !*Session {
        const client = try open(self.made.root);
        self.client = client;
        client.net_live = try Live.join(allocator, std.testing.io, client, self.network.transport(1), null, .{ .hub = 0 }, .{ .model = .state_sync });
        self.run(90);
        try expect(client.net_live.?.isRunning());
        return client;
    }

    fn deinit(self: *Pair) void {
        if (self.client) |client| client.deinit();
        self.host.deinit();
        self.network.destroy();
        self.made.deinit();
    }

    fn run(self: *Pair, count: usize) void {
        for (0..count) |_| {
            _ = self.host.advance(1.0 / 60.0);
            if (self.client) |client| _ = client.advance(1.0 / 60.0);
            self.network.advanceMicros(16_667);
        }
    }

    /// A new thing of the host's, drawn as a gold ball.
    fn make(self: *Pair, name: []const u8, at: [3]f32) !Entity {
        const world = &self.host.world;
        const entity = try world.createNamedEntity(name);
        try world.setComponent(entity, components.Transform, .{ .position = math.vec3(at[0], at[1], at[2]) });
        try world.setComponent(entity, components.Replicated, .{});
        try world.setComponent(entity, components.MeshRenderer, .{});
        return entity;
    }
};

fn placeOf(session: *Session, name: []const u8) ?[3]f32 {
    const entity = session.findEntityByName(name) orelse return null;
    const at: [4]f32 = world_matrices.positionOf(&session.world, entity);
    return at[0..3].*;
}

/// What the field `field`, which its script declares, is on `session`'s `name`.
fn declared(session: *Session, name: []const u8, field: []const u8) !f64 {
    const entity = session.findEntityByName(name) orelse return error.NotThere;
    const script = session.world.getComponent(entity, components.ScriptComponent).?;
    const declaration = session.scripts.?.fields.get(script.getPath()).?;
    return field_access.readFloat(std.mem.asBytes(script).ptr, declaration.field(field).?);
}

/// Whether `name` is there, under `parent`.
fn isUnder(session: *Session, name: []const u8, parent: []const u8) bool {
    const child = session.findEntityByName(name) orelse return false;
    const above = session.findEntityByName(parent) orelse return false;
    return session.world.getParent(child) == above;
}

test "a flight is seen from the muzzle to the wall" {
    var pair = try Pair.begin(&.{});
    defer pair.deinit();
    const client = try pair.join();
    const world = &pair.host.world;
    const shot = try pair.make("Shot", .{ -20, 1, 12 });
    var frames: u32 = 0;
    var standing: u32 = 0;
    var first: ?f32 = null;
    var last: f32 = 0;
    for (0..140) |_| {
        // 40 m/s, and the wall is at 20.
        if (world.isAlive(shot)) {
            const transform = world.getComponentMut(shot, components.Transform).?;
            transform.position[0] += 40.0 / 60.0;
            if (transform.position[0] >= 20) world.destroyEntity(shot);
        }
        pair.run(1);
        const at = placeOf(client, "Shot") orelse continue;
        if (first == null) first = at[0] else if (@abs(at[0] - last) < 0.01) standing += 1;
        last = at[0];
        frames += 1;
    }
    std.debug.print("a flight from -20 to 20 m: drawn for {d} frames of 60, from {d:.1} m to {d:.1} m, standing still in {d}\n", .{ frames, first orelse 0, last, standing });
    try expect(first.? < -18 and last > 18);
    try expect(standing <= 2 and frames >= 57 and frames <= 62);
}

test "a thing goes when the picture gets there, and at once beside the player" {
    var pair = try Pair.begin(&.{});
    defer pair.deinit();
    const client = try pair.join();
    const near = try pair.make("Near", .{ 0.5, 0.5, 0.5 });
    const far = try pair.make("Far", .{ 9, 0.5, 9 });
    pair.run(60);
    try expect(placeOf(client, "Near") != null and placeOf(client, "Far") != null);
    pair.host.world.destroyEntity(near);
    pair.host.world.destroyEntity(far);
    var near_frames: u32 = 0;
    var far_frames: u32 = 0;
    for (0..60) |_| {
        pair.run(1);
        near_frames += @intFromBool(placeOf(client, "Near") != null);
        far_frames += @intFromBool(placeOf(client, "Far") != null);
    }
    std.debug.print("gone on the host: beside the player it is there {d} frames more, 12 m off {d}\n", .{ near_frames, far_frames });
    // The others are drawn 100 ms behind the newest snapshot, six frames.
    try expect(far_frames >= near_frames + 4 and far_frames <= near_frames + 8);
}

test "what is under a thing comes with it, goes with it, and comes back with it" {
    var pair = try Pair.begin(&.{});
    defer pair.deinit();
    const client = try pair.join();
    const world = &pair.host.world;
    const lantern = try pair.make("Lantern", .{ 6, 0, 6 });
    world.getComponentMut(lantern, components.Replicated).?.relevance = 20;
    // Its look, which no snapshot speaks of.
    const lamp = try world.createNamedEntity("Lamp");
    try world.setComponent(lamp, components.Transform, .{ .position = math.vec3(0, 2, 0) });
    try world.setComponent(lamp, components.MeshRenderer, .{});
    try world.setParent(lamp, lantern);
    const glow = try world.createNamedEntity("Glow");
    try world.setComponent(glow, components.LightComponent, .{ .intensity = 3 });
    try world.setParent(glow, lamp);
    pair.run(40);
    const came = isUnder(client, "Lamp", "Lantern") and isUnder(client, "Glow", "Lamp");

    world.getComponentMut(lantern, components.Transform).?.position[0] = 90;
    pair.run(40);
    const left = client.findEntityByName("Lantern") == null and client.findEntityByName("Lamp") == null and client.findEntityByName("Glow") == null;
    world.getComponentMut(lantern, components.Transform).?.position[0] = 6;
    pair.run(40);
    const back = isUnder(client, "Lamp", "Lantern") and isUnder(client, "Glow", "Lamp");

    for ([_]Entity{ glow, lamp, lantern }) |entity| world.destroyEntity(entity);
    pair.run(40);
    var stayed: u32 = 0;
    for ([_][]const u8{ "Lantern", "Lamp", "Glow" }) |name| stayed += @intFromBool(client.findEntityByName(name) != null);
    std.debug.print("a lantern: its lamp came {}, left {}, came back {}; {d} of the three stayed when it went\n", .{ came, left, back, stayed });
    try expect(came and left and back);
    try expectEqual(@as(u32, 0), stayed);
    const place = placeOf(client, "Two").?;
    try expect(@abs(place[0]) < 0.5);
}

test "what is under a thing of the scene goes with it" {
    var pair = try Pair.begin(&.{
        .{ .name = "Tower", .json = "{\"Transform\":{\"position\":[8,0,8]},\"Replicated\":{}}" },
        .{ .name = "Roof", .json = "{\"Transform\":{\"position\":[0,3,0]},\"MeshRenderer\":{}}", .parent = "Tower" },
    });
    defer pair.deinit();
    const client = try pair.join();
    try expect(isUnder(client, "Roof", "Tower"));
    for ([_][]const u8{ "Roof", "Tower" }) |name| pair.host.world.destroyEntity(pair.host.findEntityByName(name).?);
    pair.run(40);
    try expect(client.findEntityByName("Tower") == null);
    try expect(client.findEntityByName("Roof") == null);
}

test "what a carrier leaves behind on the host stays on a client's screen, and only that" {
    const scene = [_]sync_project.Extra{
        .{ .name = "Truck", .json = "{\"Transform\":{\"position\":[8,0,8]},\"Replicated\":{}}" },
        .{ .name = "Cargo", .json = "{\"Transform\":{\"position\":[3,1,0]},\"MeshRenderer\":{},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{}}", .parent = "Truck" },
        .{ .name = "Strap", .json = "{\"Transform\":{},\"MeshRenderer\":{}}", .parent = "Cargo" },
        .{ .name = "Wheel", .json = "{\"Transform\":{},\"MeshRenderer\":{}}", .parent = "Truck" },
    };
    // For one who is there when it happens, and one who comes later.
    for ([_]bool{ false, true }) |late| {
        var pair = try Pair.begin(&scene);
        defer pair.deinit();
        const host = &pair.host.world;
        if (!late) _ = try pair.join();
        // A smoke of this machine's own, which the host knows nothing of.
        if (pair.client) |client| {
            const smoke = try client.world.createNamedEntity("Smoke");
            try client.world.setParent(smoke, client.findEntityByName("Truck").?);
        }
        for ([_][]const u8{ "Wheel", "Truck" }) |name| host.destroyEntity(pair.host.findEntityByName(name).?);
        pair.run(10);
        const client = if (late) try pair.join() else pair.client.?;
        pair.run(40);
        for ([_][]const u8{ "Truck", "Wheel" }) |name| try expect(client.findEntityByName(name) == null);
        try expect(isUnder(client, "Strap", "Cargo"));
        // Where the world leaves it, on both.
        try expectEqual(placeOf(pair.host, "Cargo").?, placeOf(client, "Cargo").?);
        try expect(late or client.findEntityByName("Smoke") != null);
        // The host's next thing on its id is not two things here.
        const cargo = pair.host.findEntityByName("Cargo").?;
        host.destroyEntity(cargo);
        try expectEqual(cargo, try pair.make("Next", .{ -6, 1, 6 }));
        pair.run(40);
        try expect(client.findEntityByName("Cargo") == null and placeOf(client, "Next") != null);
        // Its strap is there still, as on the host.
        try expect(client.findEntityByName("Strap") != null);
    }
}

test "a thing made in the match leaves behind on a client what it leaves on the host" {
    var pair = try Pair.begin(&.{});
    defer pair.deinit();
    const client = try pair.join();
    const world = &pair.host.world;
    const cart = try pair.make("Cart", .{ 6, 0, 6 });
    for ([_][]const u8{ "Crate", "Lamp" }) |name| {
        const part = try world.createNamedEntity(name);
        try world.setComponent(part, components.Transform, .{ .position = math.vec3(0, 2, 0) });
        try world.setComponent(part, components.MeshRenderer, .{});
        try world.setParent(part, cart);
    }
    pair.run(40);
    try expect(isUnder(client, "Crate", "Cart") and isUnder(client, "Lamp", "Cart"));
    const crate = pair.host.findEntityByName("Crate").?;
    for ([_]Entity{ pair.host.findEntityByName("Lamp").?, cart }) |entity| world.destroyEntity(entity);
    pair.run(40);
    try expect(client.findEntityByName("Cart") == null and client.findEntityByName("Lamp") == null);
    try expectEqual(placeOf(pair.host, "Crate").?, placeOf(client, "Crate").?);
    // Another cart, and a part of it on that crate's id.
    world.destroyEntity(crate);
    const other = try pair.make("Other", .{ -6, 0, 6 });
    const box = try world.createNamedEntity("Box");
    try world.setComponent(box, components.Transform, .{});
    try world.setParent(box, other);
    try expect(other == crate or box == crate);
    pair.run(40);
    try expect(client.findEntityByName("Crate") == null and isUnder(client, "Box", "Other"));
}

test "a thing and the next one on its id are two" {
    var pair = try Pair.begin(&.{});
    defer pair.deinit();
    const client = try pair.join();
    const old = try pair.make("Old", .{ 7, 1, 7 });
    pair.run(40);
    try expect(placeOf(client, "Old") != null);
    pair.host.world.destroyEntity(old);
    const new = try pair.make("New", .{ -7, 1, 7 });
    try expectEqual(old, new);
    var neither: u32 = 0;
    var both: u32 = 0;
    for (0..40) |_| {
        pair.run(1);
        const has_old = placeOf(client, "Old") != null;
        const has_new = placeOf(client, "New") != null;
        neither += @intFromBool(!has_old and !has_new);
        both += @intFromBool(has_old and has_new);
        // It is drawn where it was until it goes: never where the next one is.
        if (placeOf(client, "Old")) |at| try std.testing.expectApproxEqAbs(@as(f32, 7), at[0], 0.05);
    }
    std.debug.print("one thing for another on the same id: {d} frames with neither, {d} with both; at the end the old one is there {}, the new one {}\n", .{ neither, both, placeOf(client, "Old") != null, placeOf(client, "New") != null });
    try expect(placeOf(client, "Old") == null);
    try std.testing.expectApproxEqAbs(@as(f32, -7), placeOf(client, "New").?[0], 0.05);
    try expect(neither == 0 and both == 0);
}

test "a thing that takes more than a message to tell of arrives whole" {
    var pair = try Pair.begin(&.{});
    defer pair.deinit();
    const client = try pair.join();
    const library = try pair.make("Library", .{ 5, 0, 5 });
    var shelf = components.Variables{};
    const rows = shelf.vars.len;
    for (shelf.vars[0..rows], 0..) |*row, index| {
        var name: [12]u8 = undefined;
        row.setName(try std.fmt.bufPrint(&name, "book {d}", .{index}));
        row.kind = .text;
        var text: [40]u8 = undefined;
        for (&text, 0..) |*letter, at| letter.* = 'a' + @as(u8, @intCast((index * 7 + at * (index + 3)) % 26));
        row.setText(&text);
    }
    shelf.var_count = @intCast(rows);
    try pair.host.world.setComponent(library, components.Variables, shelf);
    pair.run(60);
    const copy = client.findEntityByName("Library") orelse {
        std.debug.print("a thing of {d} written rows never came\n", .{rows});
        return error.TestUnexpectedResult;
    };
    const read = client.world.getComponentMut(copy, components.Variables).?;
    try expectEqual(@as(u8, @intCast(rows)), read.var_count);
    for (shelf.vars[0..rows], read.vars[0..rows]) |*wrote, *found| {
        try std.testing.expectEqualStrings(wrote.getName(), found.getName());
        try std.testing.expectEqualStrings(wrote.getText(), found.getText());
    }
}

test "what a thing's components name is this machine's entity" {
    var pair = try Pair.begin(&.{});
    defer pair.deinit();
    const client = try pair.join();
    // The client's own things sit on the ids the host hands out next.
    for (0..4) |_| _ = try client.world.createNamedEntity("Mine");
    const head = try pair.make("Head", .{ 6, 1, 6 });
    const face = try pair.make("Face", .{ 6, 1, 7 });
    try pair.host.world.setComponent(face, components.FaceShading, .{ .head = head });
    pair.run(40);
    const head_here = client.findEntityByName("Head").?;
    try expect(head_here != head);
    try expectEqual(head_here, client.world.getComponent(client.findEntityByName("Face").?, components.FaceShading).?.head);
}

test "a thing comes with what its script's declared fields are by then, and no client hears of a change after that" {
    var pair = try Pair.begin(&.{});
    defer pair.deinit();
    try pair.made.write("scripts/turret.lua",
        \\zigame.fields { speed = { 5, min = 0, max = 20 }, height = { 3 } }
        \\local age = 0
        \\function on_start(self) self:set("Script", { speed = 9 }) end
        \\function on_update(self)
        \\  age = age + 1
        \\  if age == 60 then self:set("Script", { speed = 12 }) end
        \\end
    );
    const client = try pair.join();
    const turret = try pair.make("Turret", .{ 6, 1, 6 });
    var script = components.ScriptComponent{};
    script.setPath("scripts/turret.lua");
    pair.host.scripts.?.fields.applyDefaults("scripts/turret.lua", &script.values);
    try pair.host.world.setComponent(turret, components.ScriptComponent, script);
    pair.run(40);
    try expectEqual(@as(f64, 9), try declared(client, "Turret", "speed"));
    try expectEqual(@as(f64, 3), try declared(client, "Turret", "height"));
    pair.run(60);
    try expectEqual(@as(f64, 12), try declared(pair.host, "Turret", "speed"));
    try expectEqual(@as(f64, 9), try declared(client, "Turret", "speed"));
}

test "a client that comes late has what is there and nothing of what is gone, however much it is" {
    var names: [100][8]u8 = undefined;
    var coins: [100]sync_project.Extra = undefined;
    for (&coins, &names, 0..) |*coin, *name, index| {
        coin.* = .{ .name = try std.fmt.bufPrint(name, "Coin{d}", .{index}), .json = "{\"Transform\":{\"position\":[9,0,9]},\"Replicated\":{}}" };
    }
    var pair = try Pair.begin(&coins);
    defer pair.deinit();
    for (&coins) |*coin| pair.host.world.destroyEntity(pair.host.findEntityByName(coin.name).?);
    pair.run(3);
    for (0..100) |index| {
        var name: [8]u8 = undefined;
        _ = try pair.make(try std.fmt.bufPrint(&name, "Gem{d}", .{index}), .{ @floatFromInt(index), 2, 30 });
    }
    pair.run(3);
    const client = try pair.join();
    pair.run(60);
    var coins_here: u32 = 0;
    var gems_here: u32 = 0;
    for (0..100) |index| {
        var name: [8]u8 = undefined;
        coins_here += @intFromBool(client.findEntityByName(coins[index].name) != null);
        const at = placeOf(client, try std.fmt.bufPrint(&name, "Gem{d}", .{index})) orelse continue;
        gems_here += @intFromBool(@abs(at[0] - @as(f32, @floatFromInt(index))) < 0.05);
    }
    std.debug.print("a late one: {d} of the 100 coins that are gone, {d} of the 100 gems that are there\n", .{ coins_here, gems_here });
    try expectEqual(@as(u32, 0), coins_here);
    try expectEqual(@as(u32, 100), gems_here);
}

test "what it costs that a thing comes and goes" {
    var pair = try Pair.begin(&.{});
    defer pair.deinit();
    const client = try pair.join();
    const world = &pair.host.world;
    const quiet_from = pair.host.net_live.?.net.stats.bytes_sent;
    pair.run(240);
    const quiet = pair.host.net_live.?.net.stats.bytes_sent - quiet_from;

    // Ten a second for four seconds, each there for half a second.
    var mines: [40]Entity = undefined;
    var seen: u32 = 0;
    const busy_from = pair.host.net_live.?.net.stats.bytes_sent;
    for (0..240) |frame| {
        if (frame % 6 == 0) {
            const index = frame / 6;
            const along: f32 = @floatFromInt(index);
            const mine = try pair.make("Mine", .{ along * 0.37 - 7, 0.2, 9 - along * 0.13 });
            try world.setComponent(mine, components.Collider, .{ .shape = .sphere, .radius = 0.2 });
            try world.setComponent(mine, components.Lifetime, .{ .seconds = 0.5 });
            try world.setComponent(mine, components.Health, .{ .current = 1, .max = 1 });
            mines[index] = mine;
        }
        pair.run(1);
        seen = @max(seen, countOf(client, "Mine"));
    }
    const busy = pair.host.net_live.?.net.stats.bytes_sent - busy_from;
    const each = (busy - quiet) / mines.len;
    std.debug.print("a thing that comes, stands half a second and goes: {d} bytes ({d} at once at most; without them {d} bytes a second)\n", .{ each, seen, quiet / 4 });
    // 40 of them, three or so at once: none stayed away.
    try expect(seen >= 5 and seen <= 7);
    try expect(each < 110);
}

fn countOf(session: *Session, name: []const u8) u32 {
    var count: u32 = 0;
    for (session.world.entitiesWith(components.Replicated)) |entity| {
        count += @intFromBool(std.mem.eql(u8, session.world.getName(entity) orelse "", name));
    }
    return count;
}

/// What the host tells of `thing`, `spaces` bytes longer than it need be.
fn describedLong(pair: *Pair, thing: Entity, spaces: usize) ![]u8 {
    var written = try description.write(allocator, pair.host, null, thing);
    defer written.deinit(allocator);
    const honest: []const u8 = written.bytes;
    const json = description.Description.read(honest).?.json;
    const at = std.mem.indexOf(u8, honest, json).?;
    // Its length stands before it.
    var buffer: [10]u8 = undefined;
    var length: std.Io.Writer = .fixed(&buffer);
    try roster.writeVarint(&length, json.len);
    var long: std.Io.Writer.Allocating = .init(allocator);
    errdefer long.deinit();
    try long.writer.writeAll(honest[0 .. at - length.buffered().len]);
    try roster.writeVarint(&long.writer, json.len + spaces);
    try long.writer.writeAll(json[0 .. json.len - 1]);
    try long.writer.splatByteAll(' ', spaces);
    try long.writer.writeAll(honest[at + json.len - 1 ..]);
    return long.toOwnedSlice();
}

fn bytesDescribed(client: *Session) usize {
    const end = test_match.clientSync(client);
    var bytes: usize = 0;
    var remotes = end.remotes.valueIterator();
    while (remotes.next()) |remote| bytes += if (remote.spawned_as) |text| text.len else 0;
    for (end.roster.replaced.items) |*old| bytes += if (old.remote.spawned_as) |text| text.len else 0;
    return bytes;
}

test "what a host can have a client keep is bounded, and it cannot speak of a time no match gets to" {
    var pair = try Pair.begin(&.{});
    defer pair.deinit();
    const client = try pair.join();
    const thing = try pair.make("Thing", .{ 30, 1, 30 });
    pair.run(60);
    const end = test_match.clientSync(client);
    const long = try describedLong(&pair, thing, 60_000);
    defer allocator.free(long);
    const teller = &pair.host.net_live.?.driver.?.which.state_sync.host.links.items[0].roster.teller;
    // 24 MB of one thing after another on one id, each gone fifty seconds on.
    const later = end.newest_tick + 3000;
    try teller.gone(thing, .none, later);
    for (0..400) |_| {
        _ = try teller.spawn(long, later);
        try teller.gone(thing, .none, later);
    }
    pair.run(180);
    const kept = bytesDescribed(client);
    try expect(kept > client_roster.max_described / 2 and kept <= client_roster.max_described);
    try expect(!end.roster.listener.broken);

    const waiting = end.roster.replaced.items.len;
    _ = try teller.spawn(long, std.math.maxInt(u64) - 1);
    pair.run(30);
    try expect(end.roster.listener.broken);
    try expectEqual(waiting, end.roster.replaced.items.len);
    try expect(client.net_live.?.isRunning());
}

/// A client's line that says of nothing that it arrived.
const Mute = struct {
    line: transport_mod.Transport,
    mute: bool = true,

    const vtable = transport_mod.Transport.VTable{ .send = send, .receive = receive, .address = address };

    fn put(self: *Mute, client: *Session) void {
        const net = &client.net_live.?.net;
        self.line = net.transport;
        net.transport = .{ .ctx = self, .vtable = &vtable };
        for (net.peers.items) |*peer| peer.channel.transport = net.transport;
    }

    fn send(ctx: *anyopaque, to: transport_mod.Address, bytes: []const u8) transport_mod.SendError!void {
        const self: *Mute = @ptrCast(@alignCast(ctx));
        var said: [transport_mod.max_datagram]u8 = undefined;
        @memcpy(said[0..bytes.len], bytes);
        if (self.mute) said[6] &= ~channel.flag_has_ack;
        return self.line.send(to, said[0..bytes.len]);
    }

    fn receive(ctx: *anyopaque, buffer: []u8) ?transport_mod.Datagram {
        const self: *Mute = @ptrCast(@alignCast(ctx));
        return self.line.receive(buffer);
    }

    fn address(ctx: *anyopaque) transport_mod.Address {
        const self: *Mute = @ptrCast(@alignCast(ctx));
        return self.line.address();
    }
};

test "a client that never says what arrived is told no more than its line takes, and has all of it once it does" {
    var pair = try Pair.begin(&.{});
    defer pair.deinit();
    const client = try pair.join();
    var line: Mute = .{ .line = undefined };
    line.put(client);
    // As much a second as the largest budget lets it be told.
    const host = &pair.host.net_live.?.driver.?.which.state_sync.host;
    host.options.snapshot_budget = 40_000;
    var prng = std.Random.DefaultPrng.init(20261222);
    const count = 1200;
    var name: [16]u8 = undefined;
    for (0..count) |index| {
        const sign = try pair.make(try std.fmt.bufPrint(&name, "Sign{d}", .{index}), .{ 30, 1, 30 });
        // Nothing two of them have in common.
        var text: [components.label_mod.max_text_len]u8 = undefined;
        for (&text) |*letter| letter.* = prng.random().intRangeAtMost(u8, 'a', 'z');
        var label = components.Label{};
        label.setText(&text);
        try pair.host.world.setComponent(sign, components.Label, label);
    }
    const teller = &host.links.items[0].roster.teller;
    var most: usize = 0;
    for (0..120) |_| {
        pair.run(1);
        most = @max(most, teller.waiting.items.len);
    }
    std.debug.print("{d} signs for a client that says nothing: at most {d} bytes wait for it, {d} things told of so far\n", .{ count, most, host.links.items[0].roster.things.count() });
    try expect(most > 30_000 and most < 150_000);

    line.mute = false;
    pair.run(300);
    var there: usize = 0;
    for (0..count) |index| there += @intFromBool(client.findEntityByName(try std.fmt.bufPrint(&name, "Sign{d}", .{index})) != null);
    try expectEqual(@as(usize, count), there);
    try expectEqual(@as(usize, 0), teller.waiting.items.len);
}

test "what is kept from a client answers its actions as an id nobody has does, and as soon" {
    var match = try Pair.begin(&.{});
    defer match.deinit();
    const client = try match.join();
    const world = &match.host.world;
    // For their owner alone, and that is nobody.
    const coin = try match.make("Coin", .{ 9, 1, 9 });
    try world.setComponent(coin, components.Collectible, .{});
    const crate = try match.make("Crate", .{ 12, 1, 9 });
    const gun = try match.make("Gun", .{ 14, 1, 9 });
    try world.setComponent(gun, components.Shooter, .{});
    // A part of one of them, which is not `Replicated` itself.
    const lock = try world.createNamedEntity("Lock");
    try world.setParent(lock, crate);
    try world.setComponent(lock, components.Switch, .{});
    for ([_]Entity{ coin, crate, gun }) |hidden| world.getComponentMut(hidden, components.Replicated).?.audience = .owner;
    match.run(60);
    for ([_][]const u8{ "Coin", "Crate", "Gun" }) |name| try expect(client.findEntityByName(name) == null);

    const asked = [_]struct { []const u8, Entity }{ .{ "@collect", 3999 }, .{ "@collect", coin }, .{ "@collect", crate }, .{ "@shoot", gun }, .{ "@use", lock }, .{ "@shoot", 3999 } };
    const tick = match.host.net_live.?.driver.?.which.state_sync.host.tick;
    var list: [asked.len]actions.Incoming = undefined;
    for (asked, &list, 1..) |one, *action, number| action.* = .{ .number = @intCast(number), .tick = tick, .name = actions.nameHash(one[0]), .target = one[1] };
    for (0..6) |_| {
        try test_match.claim(client, &list);
        match.run(10);
    }
    try expectEqual(@as(u64, asked.len), match.host.actions.logged);
    const nobody = &match.host.actions.recent[0];
    try std.testing.expectEqualStrings("its target is gone", nobody.reason.slice());
    for (match.host.actions.recent[1..asked.len]) |*answer| {
        try std.testing.expectEqualStrings(nobody.reason.slice(), answer.reason.slice());
        // In the same tick, but for those over a client's share of one.
        try expect(answer.at - nobody.at <= 1);
    }
}
