//! **A host and its clients over a network that delays and loses, frame by
//! frame** (tests only): the host plays slot 1, the clients the next ones. A
//! test changes the host's world and looks at what each client has of it.
const std = @import("std");
const actions = @import("actions.zig");
const components = @import("../components/mod.zig");
const live_mod = @import("live.zig");
const math = @import("../math/vec.zig");
const ops_mod = @import("../ops/ops.zig");
const sim_network = @import("sim_network.zig");
const state_sync = @import("state_sync.zig");
const sync_project = @import("state_sync_test_project.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const world_mod = @import("../ecs/world.zig");

const Entity = world_mod.Entity;
const Live = live_mod.Live;
const Session = ops_mod.Session;
const allocator = std.testing.allocator;

/// Players who stand where they are put.
pub const still_players = [2][]const u8{ "scripts/player.lua", "function on_update() end" };

pub const max_clients = 15;

pub const Match = struct {
    made: sync_project.Created,
    network: *sim_network.SimNetwork,
    host: *Session,
    clients: [max_clients]*Session = undefined,
    count: usize = 0,

    pub fn begin(spec: sync_project.Spec, conditions: sim_network.Conditions) !Match {
        var made = try sync_project.createWith(spec);
        errdefer made.deinit();
        const network = try sim_network.SimNetwork.create(allocator, 1 + max_clients, conditions, 5);
        errdefer network.destroy();
        const host = try open(made.root);
        errdefer host.deinit();
        host.net_live = try Live.host(allocator, std.testing.io, host, network.transport(0), null, .{ .model = .state_sync, .expected_players = 1, .max_players = 1 + max_clients });
        var self = Match{ .made = made, .network = network, .host = host };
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

    /// The next client comes, and gets its picture.
    pub fn join(self: *Match) !*Session {
        const client = try open(self.made.root);
        self.clients[self.count] = client;
        self.count += 1;
        client.net_live = try Live.join(allocator, std.testing.io, client, self.network.transport(@intCast(self.count)), null, .{ .hub = 0 }, .{ .model = .state_sync });
        self.run(90);
        try std.testing.expect(client.net_live.?.isRunning());
        return client;
    }

    /// The next client comes; its picture does with the frames that follow.
    pub fn joinAtOnce(self: *Match) !void {
        const client = try open(self.made.root);
        self.clients[self.count] = client;
        self.count += 1;
        client.net_live = try Live.join(allocator, std.testing.io, client, self.network.transport(@intCast(self.count)), null, .{ .hub = 0 }, .{ .model = .state_sync });
    }

    pub fn deinit(self: *Match) void {
        for (self.clients[0..self.count]) |client| client.deinit();
        self.host.deinit();
        self.network.destroy();
        self.made.deinit();
    }

    pub fn run(self: *Match, frames: usize) void {
        for (0..frames) |_| {
            playFrame(self.host);
            for (self.clients[0..self.count]) |client| playFrame(client);
            self.network.advanceMicros(16_667);
        }
    }

    /// One frame of the program a game runs in: another scene stops play, and
    /// the program starts it again (`runHeadless`, `runWindowed`).
    fn playFrame(session: *Session) void {
        _ = session.advance(1.0 / 60.0);
        if (session.play_state != .playing) session.resumeGameAfterLoad();
    }

    /// The host's own end of the match.
    pub fn hostSync(self: *Match) *state_sync.Host {
        return &self.host.net_live.?.driver.?.which.state_sync.host;
    }

    /// A new thing of the host's, drawn as a cube, for `replicated` to say who
    /// is told.
    pub fn make(self: *Match, name: []const u8, at: [3]f32, replicated: components.Replicated) !Entity {
        const world = &self.host.world;
        const entity = try world.createNamedEntity(name);
        try world.setComponent(entity, components.Transform, .{ .position = math.vec3(at[0], at[1], at[2]) });
        try world.setComponent(entity, components.MeshRenderer, .{});
        try world.setComponent(entity, components.Replicated, replicated);
        return entity;
    }

    /// Put one of the host's things somewhere.
    pub fn put(self: *Match, name: []const u8, at: [3]f32) void {
        place(self.host, self.host.findEntityByName(name).?, at);
    }

    pub fn setTeam(self: *Match, name: []const u8, team: []const u8, party: []const u8) !void {
        const entity = self.host.findEntityByName(name).?;
        var side = components.Team{};
        side.setTeam(team);
        side.setParty(party);
        try self.host.world.setComponent(entity, components.Team, side);
    }
};

/// Put `entity` at `at`: a body forces move is the solver's to move.
pub fn place(session: *Session, entity: Entity, at: [3]f32) void {
    const to = math.vec3(at[0], at[1], at[2]);
    if (session.physics) |physics| {
        if (physics.shiftBody(entity, to - world_matrices.positionOf(&session.world, entity))) return;
    }
    session.world.getComponentMut(entity, components.Transform).?.position = to;
}

/// What a changed machine may send: `list` goes to the host as the client's own
/// actions, whatever its player did.
pub fn claim(client: *Session, list: []const actions.Incoming) !void {
    var buffer: [1024]u8 = undefined;
    const net = clientSync(client).net;
    try net.send(net.hostPeer().?.id, .actions, actions.encode(&buffer, list).?, false);
}

/// A client's end of its match.
pub fn clientSync(session: *Session) *state_sync.Client {
    return &session.net_live.?.driver.?.which.state_sync.client;
}

pub fn has(session: *Session, name: []const u8) bool {
    return session.findEntityByName(name) != null;
}

pub fn placeOf(session: *Session, name: []const u8) ?[3]f32 {
    const entity = session.findEntityByName(name) orelse return null;
    const at: [4]f32 = world_matrices.positionOf(&session.world, entity);
    return at[0..3].*;
}
