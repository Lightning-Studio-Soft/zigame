//! **Predicted actions: the numbers, the queues and the wire**
//! (docs/NETWORKING.md → "Predicted actions"; `ops/action_ops.zig` runs them).
//!
//! An **action** is something a player starts: a dash, a shot, a door opened, a
//! coin taken. It has a name, the slot that started it and a **number** (each
//! slot counts its own from 1), and exactly one handler call on the host
//! decides it. On the player's own machine the same handler runs at once, as a
//! prediction; the host's answer then confirms it or takes it back.
//!
//! **Never twice, never lost.** The client repeats what the host has not
//! decided yet (`Outbox`), so a lost datagram costs nothing. The host runs the
//! actions of one slot in number order, each once (`Inbox.next`): a repeat, a
//! duplicate or a number it has passed is dropped, a number that has not
//! arrived holds the ones after it. Its answer goes with the next snapshots,
//! *decided up to N, these of them refused*, until the client has read one that
//! says it, so an answer is as sure to arrive as the state that belongs to it.
//!
//! This file knows no Session and no World: it is what both ends share.
const std = @import("std");
const quantize = @import("quantize.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const EntityRef = @import("../ecs/entity_ref.zig").EntityRef;

const Entity = sparse_set.Entity;
const BitReader = quantize.BitReader;
const BitWriter = quantize.BitWriter;

/// Longest action name.
pub const max_name_len: usize = 31;
/// Longest reason of a refusal, as it travels.
pub const max_reason_len: usize = 31;
/// Longest data of one action, as JSON.
pub const max_data_len: usize = 160;
/// Actions of one slot the host has not decided yet: past it the client
/// refuses to start another ("too many at once").
pub const max_undecided: usize = 32;
/// The furthest ahead of the host's tick an action may claim to be.
pub const max_ahead: u64 = 256;
/// Refusals one snapshot tells; the rest go with the next one.
pub const max_told: usize = 4;
/// Every tick an action is sent for this many ticks, then every
/// `resend_interval`-th until the host has decided it.
pub const eager_ticks: u64 = 4;
pub const resend_interval: u64 = 4;
/// The most bytes `Inbox.writeAnswers` writes.
pub const max_answer_len: usize = 1 + 5 + 5 + 1 + max_told * (5 + 1 + max_reason_len);

/// A short text held in place.
pub fn Text(comptime capacity: u8) type {
    return struct {
        bytes: [capacity]u8 = @splat(0),
        len: u8 = 0,

        const Self = @This();

        /// `text`, cut to what fits (never inside a character).
        pub fn of(text: []const u8) Self {
            var self = Self{};
            var len = @min(text.len, capacity);
            while (len > 0 and len < text.len and text[len] & 0xC0 == 0x80) len -= 1;
            @memcpy(self.bytes[0..len], text[0..len]);
            self.len = @intCast(len);
            return self;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}

pub const Name = Text(max_name_len);
pub const Reason = Text(max_reason_len);
pub const Data = Text(max_data_len);

/// Which part of the tick started it, and so where the host runs it: a
/// component's action with the behaviours, a script's with the scripts.
pub const Phase = enum(u1) { behaviours, scripts };

/// One action, on either side.
pub const Action = struct {
    name: Name = .{},
    /// The player that started it, from 1; 0 is the world.
    slot: u8 = 0,
    /// Its number among the slot's, from 1.
    number: u32 = 0,
    /// The tick it was started in.
    tick: u64 = 0,
    phase: Phase = .scripts,
    /// The entity it is about, in this side's ids.
    target: ?Entity = null,
    /// What else it says, as JSON; empty for nothing.
    data: Data = .{},
    /// Ticks after `tick` it runs in (the host, when it came late).
    late: u32 = 0,
    /// The number the host drew for the match; 0 alone.
    luck: u32 = 0,

    /// **The same seed on every side**, positive: what a handler rolls with it
    /// (a spread, a critical hit) comes out alike on the player's machine and
    /// on the host, and otherwise in the next match.
    pub fn seed(self: *const Action) u32 {
        var hash = std.hash.Wyhash.init(0x5a47_4e41);
        var key: [9]u8 = undefined;
        key[0] = self.slot;
        std.mem.writeInt(u32, key[1..5], self.number, .little);
        std.mem.writeInt(u32, key[5..9], self.luck, .little);
        hash.update(&key);
        hash.update(self.name.slice());
        return @intCast(1 + (hash.final() >> 33) % std.math.maxInt(i32));
    }
};

/// An action's name as it travels: both sides have the names, so 32 bits are
/// enough.
pub fn nameHash(name: []const u8) u32 {
    return @truncate(std.hash.Wyhash.hash(0x6e61_6d65, name));
}

/// What a handler answered.
pub const Verdict = union(enum) {
    done,
    refused: Reason,

    pub fn refuse(reason: []const u8) Verdict {
        return .{ .refused = Reason.of(reason) };
    }
};

// ─── The client's message ────────────────────────────────────────────────────

/// An action as it travels to the host.
pub const Incoming = struct {
    number: u32 = 0,
    tick: u64 = 0,
    phase: Phase = .scripts,
    name: u32 = 0,
    /// In the host's ids.
    target: ?Entity = null,
    /// The entry of the roster that told the client of it, 0 when it came with
    /// the scene: by the time this arrives the id may be somebody else's.
    told: u32 = 0,
    data: Data = .{},
    // The host's own words (`state_sync_host.zig`), never on the wire.
    /// How far behind its tick the player saw the others then, quarter ticks,
    /// and how far behind this client's player can have seen them at all.
    view_lag: u8 = 0,
    view_most: u8 = std.math.maxInt(u8),
    /// Whom the client means with `target`; null: it has no such thing.
    who: ?EntityRef = null,
};

// actions (client → host, unreliable, in the ticks something is undecided): a
// bit stream
//   varint first number | varint count (1 … `max_undecided`), then the actions
//   of the numbers from there: varint ticks after the one before (the first:
//   its tick) | u1 phase | u32 name hash | u1 a target [varint host id
//   | varint the roster's entry that told of it] | varint data length | the data

/// Write `list` (numbers one after another) into `out`; null when it does not
/// fit or there is nothing to say.
pub fn encode(out: []u8, list: []const Incoming) ?[]const u8 {
    if (list.len == 0 or list.len > max_undecided) return null;
    var writer = BitWriter.init(out);
    writer.varint(list[0].number);
    writer.varint(list.len);
    var tick: u64 = 0;
    for (list, 0..) |*action, index| {
        std.debug.assert(action.number == list[0].number + index);
        writer.varint(action.tick - tick);
        tick = action.tick;
        writer.bits(@backingInt(action.phase), 1);
        writer.bits(action.name, 32);
        writer.flag(action.target != null);
        if (action.target) |target| {
            writer.varint(target);
            writer.varint(action.told);
        }
        writer.varint(action.data.len);
        writer.bytes(action.data.slice());
    }
    if (writer.overflow) return null;
    return out[0..writer.byteLen()];
}

/// What a client's message holds, or null when it is not one.
pub fn decode(bytes: []const u8, out: *[max_undecided]Incoming) ?[]Incoming {
    return decodeOf(bytes, out) catch null;
}

fn decodeOf(bytes: []const u8, out: *[max_undecided]Incoming) error{ Truncated, Malformed }![]Incoming {
    var reader = BitReader.init(bytes);
    const first = std.math.cast(u32, try reader.varint()) orelse return error.Malformed;
    const count = try reader.varint();
    if (first == 0 or count == 0 or count > max_undecided) return error.Malformed;
    if (first > std.math.maxInt(u32) - max_undecided) return error.Malformed;
    var tick: u64 = 0;
    for (out[0..@intCast(count)], 0..) |*action, index| {
        const step = try reader.varint();
        tick = std.math.add(u64, tick, step) catch return error.Malformed;
        action.* = .{ .number = first + @as(u32, @intCast(index)), .tick = tick };
        action.phase = @fromBackingInt(@intCast(try reader.bits(1)));
        action.name = @intCast(try reader.bits(32));
        if (try reader.flag()) {
            action.target = std.math.cast(Entity, try reader.varint()) orelse return error.Malformed;
            action.told = std.math.cast(u32, try reader.varint()) orelse return error.Malformed;
        }
        const len = try reader.varint();
        if (len > max_data_len) return error.Malformed;
        action.data.len = @intCast(len);
        try reader.bytes(action.data.bytes[0..action.data.len]);
    }
    if (reader.remaining() >= 8) return error.Malformed;
    return out[0..@intCast(count)];
}

// ─── The client's side ───────────────────────────────────────────────────────

/// **What the host has not decided yet**, oldest first, and when to say it
/// again.
pub const Outbox = struct {
    items: [max_undecided]Incoming = undefined,
    count: usize = 0,

    pub fn isFull(self: *const Outbox) bool {
        return self.count == max_undecided;
    }

    /// A new one, of the number after the last.
    pub fn add(self: *Outbox, action: Incoming) void {
        std.debug.assert(self.count < max_undecided);
        std.debug.assert(self.count == 0 or action.number == self.items[self.count - 1].number + 1);
        self.items[self.count] = action;
        self.count += 1;
    }

    /// The host has decided every number up to `number`.
    pub fn drop(self: *Outbox, number: u32) void {
        var gone: usize = 0;
        while (gone < self.count and self.items[gone].number <= number) gone += 1;
        std.mem.copyForwards(Incoming, self.items[0 .. self.count - gone], self.items[gone..self.count]);
        self.count -= gone;
    }

    /// What tick `now` sends: every action from the oldest that is due on, so
    /// the numbers in a message have no gap. Empty when nothing is due.
    pub fn due(self: *const Outbox, now: u64) []const Incoming {
        for (self.items[0..self.count], 0..) |*action, index| {
            const age = now -| action.tick;
            if (age < eager_ticks or age % resend_interval == 0) return self.items[index..self.count];
        }
        return &.{};
    }
};

// ─── The host's side ─────────────────────────────────────────────────────────

const Refusal = struct {
    number: u32,
    reason: Reason,
    /// The first snapshot that told it.
    told_in: ?u32 = null,
};

/// **What one client asked for**: held until its number and its tick come,
/// and what was decided, until the client has read it.
pub const Inbox = struct {
    /// The number decided next.
    next: u32 = 1,
    waiting: [max_undecided]Incoming = undefined,
    /// Which of `waiting` hold something (`number % max_undecided`).
    held: u32 = 0,
    refusals: [max_undecided]Refusal = undefined,
    refusal_count: usize = 0,
    /// The number the client is known to have heard "decided" up to.
    heard: u32 = 0,
    /// What the snapshots since say, and the first that did.
    telling: u32 = 0,
    told_in: ?u32 = null,

    fn placeOf(number: u32) u5 {
        return @intCast(number % max_undecided);
    }

    /// Whether a client's action is new, at the host's tick `now`: neither
    /// decided nor waiting already, nor past what one client may ask for.
    pub fn isNew(self: *const Inbox, action: *const Incoming, now: u64) bool {
        if (action.number < self.next or action.number - self.next >= max_undecided) return false;
        if (action.tick > now +| max_ahead) return false;
        return self.held & (@as(u32, 1) << placeOf(action.number)) == 0;
    }

    /// Take in a client's action; false when it is not new.
    pub fn offer(self: *Inbox, action: Incoming, now: u64) bool {
        if (!self.isNew(&action, now)) return false;
        const place = placeOf(action.number);
        self.waiting[place] = action;
        self.held |= @as(u32, 1) << place;
        return true;
    }

    /// The next action, once its tick has come (and, in that tick, its part
    /// of it).
    pub fn front(self: *const Inbox, now: u64, phase: Phase) ?*const Incoming {
        const place = placeOf(self.next);
        if (self.held & (@as(u32, 1) << place) == 0) return null;
        const action = &self.waiting[place];
        if (action.tick > now) return null;
        if (action.tick == now and @backingInt(action.phase) > @backingInt(phase)) return null;
        return action;
    }

    /// `front` was decided: `reason` null when it was done.
    pub fn decide(self: *Inbox, reason: ?Reason) void {
        const number = self.next;
        self.held &= ~(@as(u32, 1) << placeOf(number));
        self.next += 1;
        const text = reason orelse return;
        if (self.refusal_count == max_undecided) {
            // The client has read none of 32: it is gone, or was never one.
            std.mem.copyForwards(Refusal, self.refusals[0 .. max_undecided - 1], self.refusals[1..]);
            self.refusal_count -= 1;
        }
        self.refusals[self.refusal_count] = .{ .number = number, .reason = text };
        self.refusal_count += 1;
    }

    /// **What snapshot `seq` says of the actions**: one bit while the client
    /// has heard everything, else how far they are decided and which were
    /// refused, with the reasons. `entries`: how many this client was told by
    /// then of what comes and goes (`roster.zig`), which is a message of its own
    /// and may come later.
    //   u1 something to say [varint decided up to | varint `entries`
    //   | varint refusals (≤ `max_told`), each: varint numbers before
    //   "decided up to" | varint reason length | the reason]
    pub fn writeAnswers(self: *Inbox, writer: *BitWriter, seq: u32, entries: u32) void {
        // Never past a refusal this snapshot has no room to tell.
        const told = @min(self.refusal_count, max_told);
        const up_to = if (told < self.refusal_count) self.refusals[told].number - 1 else self.next - 1;
        writer.flag(up_to > self.heard);
        if (up_to <= self.heard) return;
        if (up_to != self.telling or self.told_in == null) {
            self.telling = up_to;
            self.told_in = seq;
        }
        writer.varint(up_to);
        writer.varint(entries);
        writer.varint(told);
        for (self.refusals[0..told]) |*refusal| {
            if (refusal.told_in == null) refusal.told_in = seq;
            writer.varint(up_to - refusal.number);
            writer.varint(refusal.reason.len);
            writer.bytes(refusal.reason.slice());
        }
    }

    /// The client read snapshot `seq` whole: what every snapshot since then
    /// says is known to it.
    pub fn acknowledged(self: *Inbox, seq: u32) void {
        if (self.told_in) |first| {
            if (reaches(seq, first)) {
                self.heard = @max(self.heard, self.telling);
                self.told_in = null;
            }
        }
        var kept: usize = 0;
        for (self.refusals[0..self.refusal_count]) |refusal| {
            if (refusal.told_in) |first| {
                if (reaches(seq, first)) continue;
            }
            self.refusals[kept] = refusal;
            kept += 1;
        }
        self.refusal_count = kept;
    }

    /// Whether snapshot `seq` is `first` or a later one (the numbers wrap).
    fn reaches(seq: u32, first: u32) bool {
        return @as(i32, @bitCast(seq -% first)) >= 0;
    }
};

/// What a snapshot said of this client's actions.
pub const Answers = struct {
    /// Every number up to here is decided.
    up_to: u32 = 0,
    /// The roster's entries that were told by then.
    entries: u32 = 0,
    refused: [max_told]Refused = undefined,
    refused_count: usize = 0,

    pub const Refused = struct { number: u32, reason: Reason };

    /// Why the host refused `number`, or null when it did not.
    pub fn refusalOf(self: *const Answers, number: u32) ?*const Reason {
        for (self.refused[0..self.refused_count]) |*refusal| {
            if (refusal.number == number) return &refusal.reason;
        }
        return null;
    }
};

/// Read what `Inbox.writeAnswers` wrote; null when it says nothing new.
pub fn readAnswers(reader: *BitReader) quantize.ReadError!?Answers {
    if (!try reader.flag()) return null;
    var answers = Answers{};
    answers.up_to = std.math.cast(u32, try reader.varint()) orelse return error.Truncated;
    answers.entries = std.math.cast(u32, try reader.varint()) orelse return error.Truncated;
    const count = try reader.varint();
    if (count > max_told) return error.Truncated;
    for (answers.refused[0..@intCast(count)]) |*refusal| {
        const back = try reader.varint();
        if (back >= answers.up_to) return error.Truncated;
        refusal.number = answers.up_to - @as(u32, @intCast(back));
        const len = try reader.varint();
        if (len > max_reason_len) return error.Truncated;
        refusal.reason = .{ .len = @intCast(len) };
        try reader.bytes(refusal.reason.bytes[0..refusal.reason.len]);
    }
    answers.refused_count = @intCast(count);
    return answers;
}

// ─── What was counted ────────────────────────────────────────────────────────

/// One side's actions, counted.
pub const Stats = struct {
    /// Started here: predictions on a client, run at once elsewhere.
    started: u64 = 0,
    /// Refused here, before anyone else heard of them.
    turned_down: u64 = 0,
    /// Decided by the host: a client's own ones as it heard, the host's of
    /// every client.
    confirmed: u64 = 0,
    refused: u64 = 0,
    /// Run on the host later than the tick they were started in, and the most
    /// ticks one was.
    late: u64 = 0,
    late_max: u32 = 0,
};

test {
    _ = @import("actions_tests.zig");
    _ = @import("actions_every_machine_tests.zig");
}
