//! **LAN game discovery** (docs/NETWORKING.md → "LAN discovery"): compact
//! fixed-header UDP beacons so a game lobby can advertise a hosted match on
//! the local network and browse open games without typing an IP address.
//!
//! Pure protocol + table logic lives here so every unit test runs in-memory
//! with zero real sockets or network traffic (AGENTS.md Rule 5).
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Magic header identifying a zigame LAN discovery beacon ("ZGL1").
pub const magic = [4]u8{ 'Z', 'G', 'L', '1' };
/// Default UDP discovery port when a game does not specify one.
pub const default_port: u16 = 42420;
/// Maximum game name length carried in a beacon.
pub const max_name_len: usize = 48;
/// Maximum encoded beacon packet size in bytes.
pub const max_beacon_bytes: usize = 4 + 8 + 2 + 1 + 1 + 1 + 1 + max_name_len;

/// One advertised LAN game session.
pub const Beacon = struct {
    /// Game identity hash (`game_id.compute`) so clients only list matching games.
    game_id: u64 = 0,
    /// Host UDP gameplay port.
    port: u16 = 4242,
    /// Sync model (`0 = lockstep`, `1 = rollback`, `2 = state_sync`).
    model: u8 = 2,
    /// Current joined players.
    players: u8 = 1,
    /// Maximum players accepted by this host.
    max_players: u8 = 4,
    /// Human-readable lobby/server name.
    name: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,

    /// Borrow the trimmed lobby name.
    pub fn getName(self: *const Beacon) []const u8 {
        return self.name[0..@min(self.name_len, max_name_len)];
    }

    /// Set the lobby name (truncated cleanly to `max_name_len`).
    pub fn setName(self: *Beacon, text: []const u8) void {
        const len = @min(text.len, max_name_len);
        @memcpy(self.name[0..len], text[0..len]);
        @memset(self.name[len..], 0);
        self.name_len = @intCast(len);
    }

    /// Encode into `out` and return the written slice.
    pub fn encode(self: *const Beacon, out: *[max_beacon_bytes]u8) []const u8 {
        const nlen: usize = @min(self.name_len, max_name_len);
        @memcpy(out[0..4], &magic);
        std.mem.writeInt(u64, out[4..12], self.game_id, .little);
        std.mem.writeInt(u16, out[12..14], self.port, .little);
        out[14] = self.model;
        out[15] = self.players;
        out[16] = self.max_players;
        out[17] = @intCast(nlen);
        @memcpy(out[18 .. 18 + nlen], self.name[0..nlen]);
        return out[0 .. 18 + nlen];
    }

    /// Decode a received datagram; returns null if malformed or wrong magic.
    pub fn decode(bytes: []const u8) ?Beacon {
        if (bytes.len < 18) return null;
        if (!std.mem.eql(u8, bytes[0..4], &magic)) return null;
        const nlen: usize = bytes[17];
        if (nlen > max_name_len or bytes.len != 18 + nlen) return null;
        var out = Beacon{
            .game_id = std.mem.readInt(u64, bytes[4..12], .little),
            .port = std.mem.readInt(u16, bytes[12..14], .little),
            .model = bytes[14],
            .players = bytes[15],
            .max_players = bytes[16],
            .name_len = @intCast(nlen),
        };
        @memcpy(out.name[0..nlen], bytes[18 .. 18 + nlen]);
        return out;
    }
};

/// One discovered LAN host tracked in a client's lobby list.
pub const Entry = struct {
    /// Host IP string (e.g. `"192.168.1.42"`).
    host: [64]u8 = @splat(0),
    host_len: u8 = 0,
    beacon: Beacon = .{},
    last_seen_ms: u64 = 0,

    pub fn getHost(self: *const Entry) []const u8 {
        return self.host[0..@min(self.host_len, self.host.len)];
    }

    /// Format `"host:port"` into `buffer`.
    pub fn formatAddress(self: *const Entry, buffer: []u8) []const u8 {
        return std.fmt.bufPrint(buffer, "{s}:{d}", .{ self.getHost(), self.beacon.port }) catch buffer[0..0];
    }
};

/// The most LAN games a lobby lists. Beacons are anyone's UDP on the LAN,
/// so a flood of made-up hosts fills the list to here and no further.
pub const max_lobby_entries: usize = 64;

/// Deduplicated, TTL-pruned list of LAN games heard by a client.
pub const LobbyTable = struct {
    allocator: Allocator,
    entries: std.ArrayList(Entry) = .empty,
    /// Entries older than this many milliseconds are pruned by `prune`.
    ttl_ms: u64 = 5_000,

    pub fn init(allocator: Allocator) LobbyTable {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *LobbyTable) void {
        self.entries.deinit(self.allocator);
    }

    /// Record or refresh a beacon from `host_ip` at `now_ms`.
    pub fn observe(self: *LobbyTable, host_ip: []const u8, beacon: Beacon, now_ms: u64) error{OutOfMemory}!void {
        for (self.entries.items) |*entry| {
            if (std.mem.eql(u8, entry.getHost(), host_ip) and entry.beacon.port == beacon.port) {
                entry.beacon = beacon;
                entry.last_seen_ms = now_ms;
                return;
            }
        }
        // Full: make room from the expired, else this one is not listed.
        if (self.entries.items.len >= max_lobby_entries) {
            self.prune(now_ms);
            if (self.entries.items.len >= max_lobby_entries) return;
        }
        var entry = Entry{ .beacon = beacon, .last_seen_ms = now_ms };
        const hlen = @min(host_ip.len, entry.host.len);
        @memcpy(entry.host[0..hlen], host_ip[0..hlen]);
        entry.host_len = @intCast(hlen);
        try self.entries.append(self.allocator, entry);
    }

    /// Remove any host not heard from within `ttl_ms`, in one pass.
    pub fn prune(self: *LobbyTable, now_ms: u64) void {
        var kept: usize = 0;
        for (self.entries.items) |entry| {
            if (now_ms -| entry.last_seen_ms > self.ttl_ms) continue;
            self.entries.items[kept] = entry;
            kept += 1;
        }
        self.entries.shrinkRetainingCapacity(kept);
    }

    /// Discovered hosts currently alive.
    pub fn slice(self: *const LobbyTable) []const Entry {
        return self.entries.items;
    }
};

test "LAN discovery beacon roundtrips and rejects malformed packets" {
    var beacon = Beacon{
        .game_id = 0x1234_5678_9ABC_DEF0,
        .port = 4242,
        .model = 2,
        .players = 2,
        .max_players = 4,
    };
    beacon.setName("Arena Blitz LAN");
    var buffer: [max_beacon_bytes]u8 = undefined;
    const encoded = beacon.encode(&buffer);
    const decoded = Beacon.decode(encoded) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(beacon.game_id, decoded.game_id);
    try std.testing.expectEqual(beacon.port, decoded.port);
    try std.testing.expectEqual(beacon.players, decoded.players);
    try std.testing.expectEqualStrings("Arena Blitz LAN", decoded.getName());

    // Corrupted magic or truncated bytes are rejected cleanly.
    try std.testing.expect(Beacon.decode("BAD!") == null);
    try std.testing.expect(Beacon.decode(encoded[0 .. encoded.len - 1]) == null);
}

test "LobbyTable deduplicates hosts and prunes expired beacons" {
    var table = LobbyTable.init(std.testing.allocator);
    defer table.deinit();

    var beacon = Beacon{ .port = 4242, .players = 1, .max_players = 4 };
    beacon.setName("Room A");
    try table.observe("192.168.1.10", beacon, 1_000);
    beacon.players = 2;
    try table.observe("192.168.1.10", beacon, 2_000);
    try std.testing.expectEqual(@as(usize, 1), table.slice().len);
    try std.testing.expectEqual(@as(u8, 2), table.slice()[0].beacon.players);

    var addr_buf: [80]u8 = undefined;
    try std.testing.expectEqualStrings("192.168.1.10:4242", table.slice()[0].formatAddress(&addr_buf));

    table.prune(6_500);
    try std.testing.expectEqual(@as(usize, 1), table.slice().len);
    table.prune(7_500);
    try std.testing.expectEqual(@as(usize, 0), table.slice().len);
}
