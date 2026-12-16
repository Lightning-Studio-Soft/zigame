//! **The WebSocket opening handshake, RFC 6455 §4** (docs/NETWORKING.md →
//! "The browser transport"): the HTTP/1.1 upgrade a joiner sends and the
//! `101 Switching Protocols` a host answers, plus the `ws://` URLs a join
//! takes. Pure functions over bytes; `ws.zig` does the reading and writing.
//!
//! A host reads at most `max_head` bytes of request head and refuses what is
//! not a version-13 WebSocket upgrade (400, or 426 naming the version). It
//! agrees no extension and no subprotocol, so every frame after the answer is
//! plain RFC 6455 (`ws_frame.zig`). Any `Origin` is accepted: a game is
//! joined from whatever page serves it, and what keeps another game out is
//! the identity on every datagram (`channel.zig`), as over UDP.
const std = @import("std");

/// The longest request or response head read before it is refused.
pub const max_head: usize = 4096;
/// The length of a `Sec-WebSocket-Accept` value (base64 of a SHA-1).
pub const accept_len: usize = 28;
/// The GUID every accept key is made with (RFC 6455 §1.3).
const accept_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

pub const Request = struct {
    /// The request target (`/` for a bare `ws://host:port`).
    path: []const u8,
    /// `Sec-WebSocket-Key`, trimmed.
    key: []const u8,
};

pub const RequestError = error{
    /// Not `GET <path> HTTP/1.1`, or a line that is not a header.
    BadRequest,
    /// No `Upgrade: websocket`, or no `upgrade` in `Connection`.
    NotWebSocket,
    /// A `Sec-WebSocket-Version` other than 13.
    BadVersion,
    /// No `Sec-WebSocket-Key`, or not 16 bytes in base64.
    BadKey,
};

pub const ResponseError = error{
    /// Not `101` with `Upgrade: websocket`: the host (or whatever answered)
    /// would not switch.
    Refused,
    /// The accept key is not the one for the key sent.
    BadAccept,
};

/// A join target: `ws://host[:port][/path]` or `wss://…`.
pub const Url = struct {
    /// `wss://`: the TLS is a proxy's in front of the host (natively zigame
    /// speaks plain `ws://`; a browser on an https page needs `wss://`).
    secure: bool,
    /// The host without brackets (`::1` for `[::1]`).
    host: []const u8,
    port: u16,
    /// The request target, `/` when the URL has none.
    path: []const u8,
    /// `host[:port]` as written, for the `Host` header.
    authority: []const u8,
};

pub const UrlError = error{
    /// Not a `ws://` or `wss://` URL.
    NotWebSocketUrl,
    /// A `ws://` URL with no host, a bad port, or a space.
    BadUrl,
};

/// `Sec-WebSocket-Accept` for `key`: base64(SHA-1(key ++ GUID)).
pub fn acceptKey(key: []const u8, out: *[accept_len]u8) []const u8 {
    var hasher = std.crypto.hash.Sha1.init(.{});
    hasher.update(key);
    hasher.update(accept_guid);
    var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
    hasher.final(&digest);
    return std.base64.standard.Encoder.encode(out, &digest);
}

/// Where the head in `bytes` ends (just past its blank line), or null while
/// it has not ended. Past `max_head` bytes with no end, `error.TooLong`.
pub fn headEnd(bytes: []const u8) error{TooLong}!?usize {
    const window = bytes[0..@min(bytes.len, max_head)];
    if (std.mem.indexOf(u8, window, "\r\n\r\n")) |at| return at + 4;
    if (bytes.len >= max_head) return error.TooLong;
    return null;
}

/// The header lines of a head after its first line, one at a time.
const HeaderIterator = struct {
    lines: std.mem.SplitIterator(u8, .sequence),

    const Header = struct { name: []const u8, value: []const u8 };

    fn next(self: *HeaderIterator) error{BadRequest}!?Header {
        const line = self.lines.next() orelse return null;
        if (line.len == 0) return null;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.BadRequest;
        return .{
            .name = std.mem.trim(u8, line[0..colon], " \t"),
            .value = std.mem.trim(u8, line[colon + 1 ..], " \t"),
        };
    }
};

/// Whether a comma-separated header value lists `token` (any case).
fn listsToken(value: []const u8, token: []const u8) bool {
    var items = std.mem.splitScalar(u8, value, ',');
    while (items.next()) |item| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, item, " \t"), token)) return true;
    }
    return false;
}

/// **Read a joiner's upgrade request** (the head, up to its blank line).
pub fn parseRequest(head: []const u8) RequestError!Request {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    const request_line = lines.next() orelse return error.BadRequest;
    var parts = std.mem.splitScalar(u8, request_line, ' ');
    const method = parts.next() orelse return error.BadRequest;
    const path = parts.next() orelse return error.BadRequest;
    const version = parts.next() orelse return error.BadRequest;
    if (parts.next() != null) return error.BadRequest;
    if (!std.mem.eql(u8, method, "GET") or !std.mem.eql(u8, version, "HTTP/1.1") or path.len == 0) return error.BadRequest;

    var upgrade = false;
    var connection = false;
    var version_ok = false;
    var version_seen = false;
    var key: ?[]const u8 = null;
    var headers: HeaderIterator = .{ .lines = lines };
    while (try headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "upgrade")) {
            upgrade = listsToken(header.value, "websocket");
        } else if (std.ascii.eqlIgnoreCase(header.name, "connection")) {
            connection = listsToken(header.value, "upgrade");
        } else if (std.ascii.eqlIgnoreCase(header.name, "sec-websocket-version")) {
            version_seen = true;
            version_ok = std.mem.eql(u8, header.value, "13");
        } else if (std.ascii.eqlIgnoreCase(header.name, "sec-websocket-key")) {
            key = header.value;
        }
    }
    if (!upgrade or !connection) return error.NotWebSocket;
    if (!version_seen or !version_ok) return error.BadVersion;
    const sent = key orelse return error.BadKey;
    // 16 bytes in base64 are 24 characters with two of padding.
    var decoded: [18]u8 = undefined;
    const size = std.base64.standard.Decoder.calcSizeForSlice(sent) catch return error.BadKey;
    if (sent.len != 24 or size != 16) return error.BadKey;
    std.base64.standard.Decoder.decode(decoded[0..size], sent) catch return error.BadKey;
    return .{ .path = path, .key = sent };
}

/// The host's `101 Switching Protocols` for `key`.
pub fn writeResponse(out: []u8, key: []const u8) error{NoSpaceLeft}![]u8 {
    var accept: [accept_len]u8 = undefined;
    return std.fmt.bufPrint(out, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{acceptKey(key, &accept)});
}

/// The answer to a request `parseRequest` refused: 426 naming version 13
/// for a wrong version, else 400. The connection closes after it.
pub fn writeRefusal(out: []u8, reason: RequestError) error{NoSpaceLeft}![]u8 {
    return switch (reason) {
        error.BadVersion => std.fmt.bufPrint(out, "HTTP/1.1 426 Upgrade Required\r\nSec-WebSocket-Version: 13\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{}),
        else => std.fmt.bufPrint(out, "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{}),
    };
}

/// A joiner's upgrade request to `authority` (`host:port`) for `path`, with
/// `key` (base64 of 16 fresh random bytes).
pub fn writeRequest(out: []u8, authority: []const u8, path: []const u8, key: []const u8) error{NoSpaceLeft}![]u8 {
    return std.fmt.bufPrint(out, "GET {s} HTTP/1.1\r\nHost: {s}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n\r\n", .{ path, authority, key });
}

/// **A joiner checks the host's answer** (the head, up to its blank line):
/// `101`, `Upgrade: websocket`, and the accept key for the key it sent.
pub fn checkResponse(head: []const u8, key: []const u8) ResponseError!void {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    const status_line = lines.next() orelse return error.Refused;
    if (!std.mem.startsWith(u8, status_line, "HTTP/1.1 101")) return error.Refused;
    var upgrade = false;
    var accepted: ?[]const u8 = null;
    var headers: HeaderIterator = .{ .lines = lines };
    while (headers.next() catch return error.Refused) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "upgrade")) {
            upgrade = listsToken(header.value, "websocket");
        } else if (std.ascii.eqlIgnoreCase(header.name, "sec-websocket-accept")) {
            accepted = header.value;
        }
    }
    if (!upgrade) return error.Refused;
    var expected: [accept_len]u8 = undefined;
    if (!std.mem.eql(u8, accepted orelse return error.BadAccept, acceptKey(key, &expected))) return error.BadAccept;
}

/// Whether `text` is a `ws://` or `wss://` URL (any case), the join target
/// that picks the WebSocket transport over UDP.
pub fn isWebSocketUrl(text: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(text, "ws://") or std.ascii.startsWithIgnoreCase(text, "wss://");
}

/// **Parse a join URL**: `ws://host[:port][/path]` (port 80) or `wss://…`
/// (443). The host may be a name, an IPv4 literal or a bracketed IPv6 one.
pub fn parseUrl(text: []const u8) UrlError!Url {
    const secure = std.ascii.startsWithIgnoreCase(text, "wss://");
    if (!secure and !std.ascii.startsWithIgnoreCase(text, "ws://")) return error.NotWebSocketUrl;
    const rest = text[(if (secure) "wss://".len else "ws://".len)..];
    if (std.mem.indexOfAny(u8, rest, " \t\r\n") != null) return error.BadUrl;
    const path_at = std.mem.indexOfAny(u8, rest, "/?") orelse rest.len;
    const authority = rest[0..path_at];
    const path = if (path_at == rest.len) "/" else if (rest[path_at] == '?') return error.BadUrl else rest[path_at..];
    if (authority.len == 0) return error.BadUrl;
    var host: []const u8 = authority;
    var port_text: ?[]const u8 = null;
    if (authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return error.BadUrl;
        host = authority[1..close];
        const after = authority[close + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':') return error.BadUrl;
            port_text = after[1..];
        }
    } else if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
        host = authority[0..colon];
        port_text = authority[colon + 1 ..];
    }
    if (host.len == 0) return error.BadUrl;
    const port: u16 = if (port_text) |digits| blk: {
        if (digits.len == 0) return error.BadUrl;
        break :blk std.fmt.parseInt(u16, digits, 10) catch return error.BadUrl;
    } else if (secure) 443 else 80;
    return .{ .secure = secure, .host = host, .port = port, .path = path, .authority = authority };
}

test {
    _ = @import("ws_handshake_tests.zig");
}
