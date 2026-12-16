//! The WebSocket frame codec (`ws_frame.zig`) against RFC 6455: masking (the
//! RFC's own example bytes), the three length forms, fragments with a control
//! frame between them, a close in the middle of a message, bytes arriving one
//! at a time, and every malformed or oversized frame refused — the refusal
//! that drops that one peer.
const std = @import("std");
const ws_frame = @import("ws_frame.zig");
const transport = @import("transport.zig");

const Decoder = ws_frame.Decoder;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;
const expectError = std.testing.expectError;

/// Feed `bytes` into `decoder` (as a socket read would) and answer its next event.
fn feed(decoder: *Decoder, bytes: []const u8) ws_frame.DecodeError!?ws_frame.Event {
    const room = decoder.writable();
    @memcpy(room[0..bytes.len], bytes);
    decoder.commit(bytes.len);
    return decoder.next();
}

test "the RFC's masked example unmasks to its payload on the server's side" {
    // RFC 6455 §5.7, "A single-frame masked text message", with the binary
    // opcode in place of text (zigame's messages are binary).
    const bytes = [_]u8{ 0x82, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58 };
    var decoder: Decoder = .init(.server);
    const event = (try feed(&decoder, &bytes)).?;
    try expectEqualSlices(u8, "Hello", event.message);
    try expectEqual(@as(?ws_frame.Event, null), try decoder.next());
}

test "a client's frame is masked with its key and a server's is not" {
    var out: [64]u8 = undefined;
    const masked = try ws_frame.encode(&out, .binary, "Hello", .{ 0x37, 0xfa, 0x21, 0x3d });
    try expectEqualSlices(u8, &.{ 0x82, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58 }, masked);
    var plain_out: [64]u8 = undefined;
    const plain = try ws_frame.encode(&plain_out, .binary, "Hello", null);
    try expectEqualSlices(u8, &.{ 0x82, 0x05, 'H', 'e', 'l', 'l', 'o' }, plain);
    try expectEqual(masked.len, ws_frame.encodedLen(5, true));
    try expectEqual(plain.len, ws_frame.encodedLen(5, false));
}

test "a server refuses an unmasked frame and a client refuses a masked one" {
    var server: Decoder = .init(.server);
    try expectError(error.MaskRule, feed(&server, &.{ 0x82, 0x01, 'x' }));
    var client: Decoder = .init(.client);
    try expectError(error.MaskRule, feed(&client, &.{ 0x82, 0x81, 1, 2, 3, 4, 'x' ^ 1 }));
}

test "a 1200-byte datagram takes the 16-bit length and round-trips; one byte more is refused before its payload" {
    var payload: [transport.max_datagram]u8 = undefined;
    for (&payload, 0..) |*byte, index| byte.* = @truncate(index *% 7);
    var out: [transport.max_datagram + ws_frame.max_header]u8 = undefined;
    const frame = try ws_frame.encode(&out, .binary, &payload, .{ 9, 8, 7, 6 });
    try expectEqual(@as(usize, 2 + 2 + 4 + transport.max_datagram), frame.len);
    try expectEqual(@as(u8, 126), frame[1] & 0x7f);
    var decoder: Decoder = .init(.server);
    const event = (try feed(&decoder, frame)).?;
    try expectEqualSlices(u8, &payload, event.message);

    // 1201 bytes announced: refused from the header alone, never buffered.
    var oversized: Decoder = .init(.server);
    try expectError(error.TooLarge, feed(&oversized, &.{ 0x82, 0xfe, 0x04, 0xb1, 1, 2, 3, 4 }));
    // A 64-bit length, and one with its top bit set (malformed by the RFC).
    var huge: Decoder = .init(.server);
    try expectError(error.TooLarge, feed(&huge, &.{ 0x82, 0xff, 0, 0, 0, 1, 0, 0, 0, 0, 1, 2, 3, 4 }));
    var top_bit: Decoder = .init(.server);
    try expectError(error.Malformed, feed(&top_bit, &.{ 0x82, 0xff, 0x80, 0, 0, 0, 0, 0, 0, 0, 1, 2, 3, 4 }));
    // A short payload in a long length form is not the minimal encoding.
    var non_minimal: Decoder = .init(.server);
    try expectError(error.Malformed, feed(&non_minimal, &.{ 0x82, 0xfe, 0x00, 0x05, 1, 2, 3, 4 }));
}

test "fragments with a ping between them make one message, the ping comes first" {
    var out: [256]u8 = undefined;
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(std.testing.allocator);
    const mask = [4]u8{ 1, 2, 3, 4 };
    try stream.appendSlice(std.testing.allocator, try ws_frame.encodeFragment(&out, .binary, false, "Hel", mask));
    try stream.appendSlice(std.testing.allocator, try ws_frame.encode(&out, .ping, "are you there", mask));
    try stream.appendSlice(std.testing.allocator, try ws_frame.encodeFragment(&out, .continuation, true, "lo", mask));
    var decoder: Decoder = .init(.server);
    const ping = (try feed(&decoder, stream.items)).?;
    try expectEqualSlices(u8, "are you there", ping.ping);
    const message = (try decoder.next()).?;
    try expectEqualSlices(u8, "Hello", message.message);
    try expectEqual(@as(?ws_frame.Event, null), try decoder.next());
}

test "fragments past 1200 bytes in all are refused" {
    var out: [1024]u8 = undefined;
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(std.testing.allocator);
    const part: [700]u8 = @splat(0x55);
    try stream.appendSlice(std.testing.allocator, try ws_frame.encodeFragment(&out, .binary, false, &part, null));
    try stream.appendSlice(std.testing.allocator, try ws_frame.encodeFragment(&out, .continuation, true, &part, null));
    var decoder: Decoder = .init(.client);
    const room = decoder.writable();
    @memcpy(room[0..stream.items.len], stream.items);
    decoder.commit(stream.items.len);
    try expectError(error.TooLarge, decoder.next());
}

test "a close in the middle of a message ends it: the half message is never delivered" {
    var out: [64]u8 = undefined;
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(std.testing.allocator);
    try stream.appendSlice(std.testing.allocator, try ws_frame.encodeFragment(&out, .binary, false, "Hel", null));
    try stream.appendSlice(std.testing.allocator, try ws_frame.encodeClose(&out, 1001, null));
    var decoder: Decoder = .init(.client);
    const event = (try feed(&decoder, stream.items)).?;
    try expectEqual(@as(?u16, 1001), event.close);
    try expectEqual(@as(?ws_frame.Event, null), try decoder.next());
}

test "bytes arriving one at a time still make the same messages" {
    var out: [512]u8 = undefined;
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(std.testing.allocator);
    const mask = [4]u8{ 0xa1, 0xb2, 0xc3, 0xd4 };
    const long: [300]u8 = @splat(0x42);
    try stream.appendSlice(std.testing.allocator, try ws_frame.encode(&out, .binary, "first", mask));
    try stream.appendSlice(std.testing.allocator, try ws_frame.encode(&out, .binary, &long, mask));
    try stream.appendSlice(std.testing.allocator, try ws_frame.encode(&out, .pong, "", mask));
    var decoder: Decoder = .init(.server);
    var seen: u32 = 0;
    for (stream.items) |byte| {
        var event = try feed(&decoder, &.{byte});
        while (event) |got| : (event = try decoder.next()) {
            switch (seen) {
                0 => try expectEqualSlices(u8, "first", got.message),
                1 => try expectEqualSlices(u8, &long, got.message),
                2 => try expect(got == .pong),
                else => return error.TestUnexpectedResult,
            }
            seen += 1;
        }
    }
    try expectEqual(@as(u32, 3), seen);
}

test "many small frames read in one go never overflow the decoder's buffer" {
    var decoder: Decoder = .init(.client);
    var out: [64]u8 = undefined;
    var delivered: u32 = 0;
    var round: u32 = 0;
    while (round < 2000) : (round += 1) {
        const frame = try ws_frame.encode(&out, .binary, "tick", null);
        const room = decoder.writable();
        try expect(room.len >= frame.len);
        @memcpy(room[0..frame.len], frame);
        decoder.commit(frame.len);
        // Read only every third round: the buffer holds what is waiting.
        if (round % 3 == 2) {
            while (try decoder.next()) |event| {
                try expectEqualSlices(u8, "tick", event.message);
                delivered += 1;
            }
        }
    }
    while (try decoder.next()) |_| delivered += 1;
    try expectEqual(@as(u32, 2000), delivered);
}

test "malformed frames are refused: reserved bits, unknown opcodes, text, long or fragmented control frames, a stray continuation, a 1-byte close" {
    const cases = [_]struct { bytes: []const u8, err: ws_frame.DecodeError }{
        .{ .bytes = &.{ 0xc2, 0x00 }, .err = error.Malformed }, // RSV1 with no extension agreed
        .{ .bytes = &.{ 0x83, 0x00 }, .err = error.Malformed }, // opcode 3 is reserved
        .{ .bytes = &.{ 0x81, 0x01, 'x' }, .err = error.Unsupported }, // text: not this protocol
        .{ .bytes = &.{ 0x89, 0x7e, 0x00, 0x7e }, .err = error.Malformed }, // a 126-byte ping
        .{ .bytes = &.{ 0x09, 0x00 }, .err = error.Malformed }, // a fragmented ping
        .{ .bytes = &.{ 0x80, 0x00 }, .err = error.Malformed }, // a continuation with nothing begun
        .{ .bytes = &.{ 0x88, 0x01, 0x03 }, .err = error.Malformed }, // a close with half a code
    };
    for (cases) |case| {
        var decoder: Decoder = .init(.client);
        try expectError(case.err, feed(&decoder, case.bytes));
    }
    // A new message while one is still being assembled.
    var decoder: Decoder = .init(.client);
    try expectEqual(@as(?ws_frame.Event, null), try feed(&decoder, &.{ 0x02, 0x01, 'a' }));
    try expectError(error.Malformed, feed(&decoder, &.{ 0x82, 0x01, 'b' }));
}

test "an empty binary message is a message of no bytes, and a close may carry no code" {
    var decoder: Decoder = .init(.client);
    const empty = (try feed(&decoder, &.{ 0x82, 0x00 })).?;
    try expectEqual(@as(usize, 0), empty.message.len);
    const close = (try feed(&decoder, &.{ 0x88, 0x00 })).?;
    try expectEqual(@as(?u16, null), close.close);
}
