//! **How often a host is told of the joiners it turned away**
//! (docs/NETWORKING.md -> "Two versions that meet"). Anybody can send a hello,
//! thousands of them, and in the name of any address. Each is answered; a few
//! are worth a line in the log and the words in the status: one an address
//! for the same answer, and never two within seconds.
const std = @import("std");
const Address = @import("transport.zig").Address;

/// How long an address stays told: a player who comes back later is heard of
/// again.
pub const again_ms: u64 = 10 * 60 * 1000;
/// The least there is between any two.
pub const apart_ms: u64 = 5 * 1000;

/// What the host was told so far.
pub const Told = struct {
    /// As many as fit in `again_ms`, so none is forgotten before its time.
    rows: [again_ms / apart_ms]Row = undefined,
    /// How many there have been; the last one's row is before this one.
    count: usize = 0,

    const Row = struct { from: Address, answer: u8, at_ms: u64 };

    /// Whether the host is told now that the joiner at `address` got `answer`
    /// (a number of the caller's), and counts it as told when it is.
    pub fn tells(self: *Told, address: Address, answer: u8, now_ms: u64) bool {
        const from = withoutPort(address);
        for (self.rows[0..@min(self.count, self.rows.len)]) |*row| {
            const age = now_ms -| row.at_ms;
            if (age < apart_ms) return false;
            if (age < again_ms and row.answer == answer and row.from.eql(from)) return false;
        }
        self.rows[self.count % self.rows.len] = .{ .from = from, .answer = answer, .at_ms = now_ms };
        self.count += 1;
        return true;
    }
};

/// The same machine, whichever socket it sent from.
fn withoutPort(address: Address) Address {
    var from = address;
    switch (from) {
        .hub, .provider => {},
        .ip, .ws => |*ip| switch (ip.*) {
            .ip4 => |*four| four.port = 0,
            .ip6 => |*six| {
                six.port = 0;
                six.flow = 0;
            },
        },
    }
    return from;
}
