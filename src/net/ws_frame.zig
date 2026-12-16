//! **WebSocket frames, RFC 6455 §5** (docs/NETWORKING.md → "The browser
//! transport"): what `ws.zig` writes to and reads from a TCP stream once the
//! upgrade is done. One zigame datagram is one binary message; nothing else
//! is spoken here, so the codec is strict and small:
//!
//! - a client masks every frame with a fresh key, a server never does, and
//!   each side refuses the other rule (`error.MaskRule`);
//! - a data message is at most `transport.max_datagram` bytes, fragments
//!   included — a header announcing more is refused before a byte of its
//!   payload is buffered (`error.TooLarge`);
//! - control frames (close, ping, pong) carry at most 125 bytes, are never
//!   fragmented and may arrive between a message's fragments;
//! - text messages are not this protocol (`error.Unsupported`), and reserved
//!   bits, reserved opcodes, a non-minimal length or a stray continuation are
//!   malformed (`error.Malformed`).
//!
//! Any of those errors drops that one peer (the transport closes it with the
//! matching status code), never the host. Lengths a peer sends are checked
//! with `util/span.zig`, so the checks hold at wasm32's 32-bit `usize` too.
const std = @import("std");
const transport = @import("transport.zig");
const span = @import("../util/span.zig");

/// The longest header: two bytes, an 8-byte length and a 4-byte mask key.
pub const max_header: usize = 14;
/// A data message's largest payload: one datagram.
pub const max_message: usize = transport.max_datagram;
/// A control frame's largest payload (RFC 6455 §5.5).
pub const max_control: usize = 125;

pub const Opcode = enum(u4) {
    continuation = 0,
    text = 1,
    binary = 2,
    close = 8,
    ping = 9,
    pong = 10,
    _,

    fn isControl(opcode: Opcode) bool {
        return @backingInt(opcode) >= 8;
    }
};

/// The side that RECEIVES with a decoder: a server reads a client's masked
/// frames, a client reads a server's plain ones.
pub const Role = enum { client, server };

/// Close status codes this transport sends (RFC 6455 §7.4.1).
pub const close_normal: u16 = 1000;
pub const close_going_away: u16 = 1001;
pub const close_protocol_error: u16 = 1002;
pub const close_unsupported: u16 = 1003;
pub const close_too_big: u16 = 1009;

pub const DecodeError = error{
    /// Not a frame this side may receive.
    Malformed,
    /// A message, or a control frame, longer than its limit.
    TooLarge,
    /// A client's frame not masked, or a server's masked.
    MaskRule,
    /// A text message: zigame speaks binary only.
    Unsupported,
};

/// The close code a decode error is answered with.
pub fn closeCodeFor(err: DecodeError) u16 {
    return switch (err) {
        error.Malformed, error.MaskRule => close_protocol_error,
        error.TooLarge => close_too_big,
        error.Unsupported => close_unsupported,
    };
}

/// What the decoder found. Slices point into the decoder and are good until
/// its next `next`, `writable` or `commit`.
pub const Event = union(enum) {
    /// One whole binary message (fragments joined).
    message: []const u8,
    /// A ping: answer it with a pong carrying the same bytes.
    ping: []const u8,
    /// A pong, with the bytes of the ping it answers.
    pong: []const u8,
    /// The peer is closing, with its status code if it sent one.
    close: ?u16,
};

/// The bytes a frame of `payload_len` takes, with a mask key when `masked`.
pub fn encodedLen(payload_len: usize, masked: bool) usize {
    const length_bytes: usize = if (payload_len < 126) 0 else if (payload_len <= std.math.maxInt(u16)) 2 else 8;
    return 2 + length_bytes + (if (masked) @as(usize, 4) else 0) + payload_len;
}

/// One whole frame (`fin` set) of `opcode` into `out`, masked with `mask`
/// when given (a client's frames). Answers the bytes written.
pub fn encode(out: []u8, opcode: Opcode, payload: []const u8, mask: ?[4]u8) error{NoSpaceLeft}![]u8 {
    return encodeFragment(out, opcode, true, payload, mask);
}

/// A frame that may be one fragment of a message: `fin` false on all but
/// the last, `.continuation` after the first.
pub fn encodeFragment(out: []u8, opcode: Opcode, fin: bool, payload: []const u8, mask: ?[4]u8) error{NoSpaceLeft}![]u8 {
    const total = encodedLen(payload.len, mask != null);
    if (out.len < total) return error.NoSpaceLeft;
    out[0] = (if (fin) @as(u8, 0x80) else 0) | @as(u8, @backingInt(opcode));
    const mask_bit: u8 = if (mask != null) 0x80 else 0;
    var at: usize = 2;
    if (payload.len < 126) {
        out[1] = mask_bit | @as(u8, @intCast(payload.len));
    } else if (payload.len <= std.math.maxInt(u16)) {
        out[1] = mask_bit | 126;
        std.mem.writeInt(u16, out[2..4], @intCast(payload.len), .big);
        at = 4;
    } else {
        out[1] = mask_bit | 127;
        std.mem.writeInt(u64, out[2..10], payload.len, .big);
        at = 10;
    }
    if (mask) |key| {
        @memcpy(out[at .. at + 4], &key);
        at += 4;
        for (payload, 0..) |byte, index| out[at + index] = byte ^ key[index % 4];
    } else {
        @memcpy(out[at .. at + payload.len], payload);
    }
    return out[0..total];
}

/// A close frame carrying `code`.
pub fn encodeClose(out: []u8, code: u16, mask: ?[4]u8) error{NoSpaceLeft}![]u8 {
    var payload: [2]u8 = undefined;
    std.mem.writeInt(u16, &payload, code, .big);
    return encode(out, .close, &payload, mask);
}

/// A frame header, parsed.
const Header = struct {
    fin: bool,
    opcode: Opcode,
    mask: ?[4]u8,
    payload_len: usize,
    header_len: usize,
};

/// The header at the start of `bytes`, or null while it is incomplete. Every
/// limit that a header alone decides is checked here, before any payload.
fn parseHeader(bytes: []const u8, role: Role) DecodeError!?Header {
    if (bytes.len < 2) return null;
    const first = bytes[0];
    const second = bytes[1];
    // RSV1-3: no extension was agreed, so none may be set.
    if (first & 0x70 != 0) return error.Malformed;
    const opcode: Opcode = @fromBackingInt(@intCast(@as(u4, @truncate(first))));
    switch (opcode) {
        .continuation, .binary, .close, .ping, .pong => {},
        .text => return error.Unsupported,
        _ => return error.Malformed,
    }
    const fin = first & 0x80 != 0;
    const masked = second & 0x80 != 0;
    switch (role) {
        .server => if (!masked) return error.MaskRule,
        .client => if (masked) return error.MaskRule,
    }
    const short: u8 = second & 0x7f;
    var at: usize = 2;
    var length: u64 = short;
    if (short == 126) {
        if (bytes.len < 4) return null;
        length = std.mem.readInt(u16, bytes[2..4], .big);
        if (length < 126) return error.Malformed;
        at = 4;
    } else if (short == 127) {
        if (bytes.len < 10) return null;
        length = std.mem.readInt(u64, bytes[2..10], .big);
        if (length & (@as(u64, 1) << 63) != 0) return error.Malformed;
        if (length <= std.math.maxInt(u16)) return error.Malformed;
        at = 10;
    }
    if (opcode.isControl()) {
        if (!fin) return error.Malformed;
        if (length > max_control) return error.Malformed;
    } else if (length > max_message) {
        return error.TooLarge;
    }
    var key: ?[4]u8 = null;
    if (masked) {
        if (bytes.len < at + 4) return null;
        key = bytes[at..][0..4].*;
        at += 4;
    }
    return .{ .fin = fin, .opcode = opcode, .mask = key, .payload_len = @intCast(length), .header_len = at };
}

/// **One direction of one connection**: bytes go in as the socket delivers
/// them (`writable` + `commit`), events come out (`next`). Fixed size, no
/// allocation: a whole frame always fits once the consumed bytes are moved
/// out of the way.
pub const Decoder = struct {
    role: Role,
    /// Received bytes not yet decoded: `buffer[start..end]`.
    buffer: [2 * (max_header + max_message)]u8 = undefined,
    start: usize = 0,
    end: usize = 0,
    /// A message being assembled from fragments.
    message: [max_message]u8 = undefined,
    message_len: usize = 0,
    in_message: bool = false,
    /// The last whole message, handed out by `next`.
    delivered: [max_message]u8 = undefined,

    pub fn init(role: Role) Decoder {
        return .{ .role = role };
    }

    /// Where the next socket read goes. Never empty: room for at least one
    /// whole frame is made by moving what is still undecoded to the front.
    pub fn writable(self: *Decoder) []u8 {
        if (self.start > 0 and self.buffer.len - self.end < max_header + max_message) {
            const pending = self.end - self.start;
            std.mem.copyForwards(u8, self.buffer[0..pending], self.buffer[self.start..self.end]);
            self.start = 0;
            self.end = pending;
        }
        return self.buffer[self.end..];
    }

    /// `count` bytes were read into `writable()`.
    pub fn commit(self: *Decoder, count: usize) void {
        std.debug.assert(span.fits(usize, self.end, count, self.buffer.len));
        self.end += count;
    }

    /// The next event, or null until more bytes arrive. An error means the
    /// peer broke the protocol: close it (`closeCodeFor`) and read no more.
    pub fn next(self: *Decoder) DecodeError!?Event {
        while (true) {
            const pending = self.buffer[self.start..self.end];
            const header = (try parseHeader(pending, self.role)) orelse return null;
            if (!span.fits(usize, header.header_len, header.payload_len, pending.len)) return null;
            const payload = self.buffer[self.start + header.header_len ..][0..header.payload_len];
            self.start += header.header_len + header.payload_len;
            if (self.start == self.end) {
                self.start = 0;
                self.end = 0;
            }
            if (header.mask) |key| {
                for (payload, 0..) |*byte, index| byte.* ^= key[index % 4];
            }
            switch (header.opcode) {
                .ping => return .{ .ping = payload },
                .pong => return .{ .pong = payload },
                .close => {
                    // A close ends the stream: a half-assembled message is dropped.
                    self.in_message = false;
                    self.message_len = 0;
                    if (payload.len == 0) return .{ .close = null };
                    if (payload.len < 2) return error.Malformed;
                    return .{ .close = std.mem.readInt(u16, payload[0..2], .big) };
                },
                .binary, .continuation => {
                    if (header.opcode == .binary) {
                        if (self.in_message) return error.Malformed;
                        self.in_message = true;
                        self.message_len = 0;
                    } else if (!self.in_message) {
                        return error.Malformed;
                    }
                    if (!span.fits(usize, self.message_len, payload.len, max_message)) return error.TooLarge;
                    @memcpy(self.message[self.message_len..][0..payload.len], payload);
                    self.message_len += payload.len;
                    if (!header.fin) continue;
                    self.in_message = false;
                    // Copied out: the buffer may move on the next read.
                    @memcpy(self.delivered[0..self.message_len], self.message[0..self.message_len]);
                    return .{ .message = self.delivered[0..self.message_len] };
                },
                .text, _ => unreachable, // refused by parseHeader
            }
        }
    }
};

test {
    _ = @import("ws_frame_tests.zig");
}
