//! The numbers, the queues and the wire of predicted actions
//! (docs/NETWORKING.md → "Predicted actions").
const std = @import("std");
const actions = @import("actions.zig");
const quantize = @import("quantize.zig");

const testing = std.testing;
const Incoming = actions.Incoming;
const Inbox = actions.Inbox;
const Outbox = actions.Outbox;
const Reason = actions.Reason;

fn asked(number: u32, tick: u64) Incoming {
    return .{ .number = number, .tick = tick, .name = actions.nameHash("dash") };
}

test "an action travels whole: its number, tick, phase, name, target and data" {
    var list: [3]Incoming = .{ asked(7, 1000), asked(8, 1000), asked(9, 1042) };
    list[0].phase = .behaviours;
    list[1].target = 4095;
    list[1].told = 70_000;
    list[2].data = actions.Data.of("{\"to\":[1,2,3]}");
    var buffer: [256]u8 = undefined;
    const bytes = actions.encode(&buffer, &list).?;
    var out: [actions.max_undecided]Incoming = undefined;
    const read = actions.decode(bytes, &out).?;
    try testing.expectEqual(@as(usize, 3), read.len);
    for (list, read) |sent, got| {
        try testing.expectEqual(sent.number, got.number);
        try testing.expectEqual(sent.tick, got.tick);
        try testing.expectEqual(sent.phase, got.phase);
        try testing.expectEqual(sent.name, got.name);
        try testing.expectEqual(sent.target, got.target);
        try testing.expectEqual(sent.told, got.told);
        try testing.expectEqualStrings(sent.data.slice(), got.data.slice());
    }
    // A plain action an hour into a match is twelve bytes.
    const one = actions.encode(&buffer, &.{asked(300, 216_000)}).?;
    try testing.expectEqual(@as(usize, 12), one.len);
}

test "a message of actions that is cut, padded or claims too much is refused whole" {
    var list: [2]Incoming = .{ asked(1, 5), asked(2, 6) };
    list[1].data = actions.Data.of("\"north\"");
    list[1].target = 12;
    var buffer: [128]u8 = undefined;
    const bytes = actions.encode(&buffer, &list).?;
    var out: [actions.max_undecided]Incoming = undefined;
    for (0..bytes.len) |cut| try testing.expect(actions.decode(bytes[0..cut], &out) == null);
    var longer: [128]u8 = undefined;
    @memcpy(longer[0..bytes.len], bytes);
    longer[bytes.len] = 0;
    try testing.expect(actions.decode(longer[0 .. bytes.len + 1], &out) == null);

    // Number 0, no action, more than the host holds, a number past the last.
    const Bad = struct { first: u64, count: u64 };
    for ([_]Bad{ .{ .first = 0, .count = 1 }, .{ .first = 1, .count = 0 }, .{ .first = 1, .count = 33 }, .{ .first = std.math.maxInt(u32), .count = 1 }, .{ .first = std.math.maxInt(u64), .count = 1 } }) |bad| {
        var writer = quantize.BitWriter.init(&buffer);
        writer.varint(bad.first);
        writer.varint(bad.count);
        writer.bits(0, 64);
        writer.bits(0, 64);
        try testing.expect(actions.decode(buffer[0..writer.byteLen()], &out) == null);
    }
    // Ticks that add up past the largest number.
    var writer = quantize.BitWriter.init(&buffer);
    writer.varint(1);
    writer.varint(2);
    writer.varint(std.math.maxInt(u64));
    writer.bits(0, 34);
    writer.varint(0);
    writer.varint(1);
    writer.bits(0, 34);
    writer.varint(0);
    try testing.expect(actions.decode(buffer[0..writer.byteLen()], &out) == null);
}

test "the host runs one client's actions in number order, each once, at its tick" {
    var inbox = Inbox{};
    // The second came first; the first is still on its way.
    try testing.expect(inbox.offer(asked(2, 11), 10));
    try testing.expect(inbox.front(11, .scripts) == null);
    try testing.expect(inbox.offer(asked(1, 11), 10));
    // The same again: a repeat and a duplicated datagram.
    try testing.expect(!inbox.offer(asked(1, 11), 10));
    try testing.expect(!inbox.offer(asked(2, 11), 10));
    // Not before its tick.
    try testing.expect(inbox.front(10, .scripts) == null);
    try testing.expectEqual(@as(u32, 1), inbox.front(11, .scripts).?.number);
    inbox.decide(null);
    try testing.expectEqual(@as(u32, 2), inbox.front(11, .scripts).?.number);
    inbox.decide(Reason.of("no charge left"));
    try testing.expect(inbox.front(11, .scripts) == null);
    // Decided: whatever still repeats them changes nothing.
    try testing.expect(!inbox.offer(asked(1, 11), 12));
    try testing.expect(!inbox.offer(asked(2, 11), 12));
    try testing.expectEqual(@as(u32, 3), inbox.next);
}

test "a component's action runs with the behaviours, a script's with the scripts" {
    var inbox = Inbox{};
    var script = asked(1, 20);
    script.phase = .scripts;
    try testing.expect(inbox.offer(script, 20));
    try testing.expect(inbox.front(20, .behaviours) == null);
    try testing.expect(inbox.front(20, .scripts) != null);
    // One that is late runs at the first chance.
    try testing.expect(inbox.front(21, .behaviours) != null);
}

test "what a client may ask for has an end" {
    var inbox = Inbox{};
    try testing.expect(!inbox.offer(asked(0, 1), 1));
    try testing.expect(inbox.offer(asked(32, 1), 1));
    try testing.expect(!inbox.offer(asked(33, 1), 1));
    // From a tick the match reaches in an hour.
    try testing.expect(!inbox.offer(asked(1, 216_000), 1));
    try testing.expect(!inbox.offer(asked(1, std.math.maxInt(u64)), 1));
}

test "a client repeats what is undecided: at once for four ticks, then every fourth" {
    var outbox = Outbox{};
    try testing.expectEqual(@as(usize, 0), outbox.due(100).len);
    outbox.add(asked(1, 100));
    var sent: usize = 0;
    for (100..130) |now| {
        if (outbox.due(now).len > 0) sent += 1;
    }
    // 100 … 103, then 104, 108 … 128.
    try testing.expectEqual(@as(usize, 11), sent);
    // A newer one goes alone while the old one is not due, and together when
    // it is: the numbers of a message have no gap.
    outbox.add(asked(2, 105));
    try testing.expectEqual(@as(usize, 1), outbox.due(105).len);
    try testing.expectEqual(@as(usize, 2), outbox.due(108).len);
    outbox.drop(1);
    try testing.expectEqual(@as(usize, 1), outbox.due(109).len);
    try testing.expectEqual(@as(u32, 2), outbox.due(109)[0].number);
    outbox.drop(2);
    try testing.expectEqual(@as(usize, 0), outbox.due(109).len);
}

/// One snapshot's answers as the client reads them.
fn told(inbox: *Inbox, seq: u32, bits: *usize) !?actions.Answers {
    var buffer: [actions.max_answer_len + 8]u8 = undefined;
    var writer = quantize.BitWriter.init(&buffer);
    inbox.writeAnswers(&writer, seq, 70_000);
    try testing.expect(!writer.overflow);
    try testing.expect(writer.byteLen() <= actions.max_answer_len);
    bits.* = writer.bit;
    var reader = quantize.BitReader.init(buffer[0..writer.byteLen()]);
    return actions.readAnswers(&reader);
}

test "an answer is told until the client has read it, and costs one bit otherwise" {
    var inbox = Inbox{};
    var bits: usize = 0;
    try testing.expect(try told(&inbox, 1, &bits) == null);
    try testing.expectEqual(@as(usize, 1), bits);

    for (1..4) |number| _ = inbox.offer(asked(@intCast(number), 5), 5);
    inbox.decide(null);
    inbox.decide(Reason.of("too far"));
    inbox.decide(null);
    // Snapshots 2 and 3 are lost: every one says it again.
    for (2..5) |seq| {
        const answers = (try told(&inbox, @intCast(seq), &bits)).?;
        try testing.expectEqual(@as(u32, 3), answers.up_to);
        try testing.expectEqual(@as(u32, 70_000), answers.entries);
        try testing.expect(answers.refusalOf(1) == null);
        try testing.expectEqualStrings("too far", answers.refusalOf(2).?.slice());
        try testing.expect(answers.refusalOf(3) == null);
    }
    // An older one than told it says nothing about it.
    inbox.acknowledged(1);
    try testing.expect(try told(&inbox, 5, &bits) != null);
    inbox.acknowledged(4);
    try testing.expect(try told(&inbox, 6, &bits) == null);
    try testing.expectEqual(@as(usize, 1), bits);
}

test "more refusals than one snapshot tells: none is ever passed over" {
    var inbox = Inbox{};
    for (1..11) |number| _ = inbox.offer(asked(@intCast(number), 5), 5);
    for (0..10) |_| inbox.decide(Reason.of("a reason of thirty-one bytes, ok"));
    var bits: usize = 0;
    var heard: [11]bool = @splat(false);
    var up_to: u32 = 0;
    var seq: u32 = 1;
    while (try told(&inbox, seq, &bits)) |answers| : (seq += 1) {
        // Every number it calls decided was refused, here or before.
        for (1..answers.up_to + 1) |number| {
            if (answers.refusalOf(@intCast(number)) != null) heard[number] = true;
            try testing.expect(heard[number]);
        }
        try testing.expect(answers.up_to > up_to);
        up_to = answers.up_to;
        inbox.acknowledged(seq);
    }
    try testing.expectEqual(@as(u32, 10), up_to);
}

test "the seed is the same on every side, positive, and its own for each action" {
    var first = actions.Action{ .name = actions.Name.of("volley"), .slot = 2, .number = 7 };
    const second = actions.Action{ .name = actions.Name.of("volley"), .slot = 2, .number = 7, .tick = 90, .late = 3, .target = 4 };
    try testing.expectEqual(first.seed(), second.seed());
    try testing.expect(first.seed() > 0 and first.seed() <= std.math.maxInt(i32));
    first.number = 8;
    try testing.expect(first.seed() != second.seed());
    first.number = 7;
    first.slot = 3;
    try testing.expect(first.seed() != second.seed());
}

test "a roll made of the seed comes out every way there is, and otherwise in the next match" {
    var action = actions.Action{ .name = actions.Name.of("open"), .slot = 2 };
    var even: usize = 0;
    var tenths: [10]usize = @splat(0);
    var alike: usize = 0;
    for (1..2001) |number| {
        action.number = @intCast(number);
        action.luck = 77;
        const seed = action.seed();
        even += @intFromBool(seed % 2 == 0);
        tenths[seed % 10] += 1;
        action.luck = 78;
        alike += @intFromBool(action.seed() % 20 == seed % 20);
    }
    try testing.expect(even > 900 and even < 1100);
    for (tenths) |count| try testing.expect(count > 150 and count < 250);
    // One in twenty comes out the same by chance.
    try testing.expect(alike > 60 and alike < 140);
}

test "a name longer than fits is cut between characters" {
    const name = actions.Name.of("ouvre-la-porte-du-château-en-été");
    try testing.expect(name.len <= actions.max_name_len);
    try testing.expect(std.unicode.utf8ValidateSlice(name.slice()));
}
