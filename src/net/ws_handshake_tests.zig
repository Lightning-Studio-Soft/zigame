//! The WebSocket opening handshake (`ws_handshake.zig`): the RFC's accept
//! key, a browser's upgrade request read and answered, a native joiner's
//! request and its check of the answer, every request that is not a
//! WebSocket upgrade refused, and the `ws://` URLs a join takes.
const std = @import("std");
const handshake = @import("ws_handshake.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

test "the accept key is the RFC's for the RFC's sample key" {
    var out: [handshake.accept_len]u8 = undefined;
    try expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", handshake.acceptKey("dGhlIHNhbXBsZSBub25jZQ==", &out));
}

/// What Chrome sends to `ws://127.0.0.1:4243/` (headers in its order and case).
const chrome_request = "GET / HTTP/1.1\r\n" ++
    "Host: 127.0.0.1:4243\r\n" ++
    "Connection: Upgrade\r\n" ++
    "Pragma: no-cache\r\n" ++
    "Cache-Control: no-cache\r\n" ++
    "User-Agent: Mozilla/5.0\r\n" ++
    "Upgrade: websocket\r\n" ++
    "Origin: http://127.0.0.1:8080\r\n" ++
    "Sec-WebSocket-Version: 13\r\n" ++
    "Accept-Encoding: gzip, deflate, br\r\n" ++
    "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
    "Sec-WebSocket-Extensions: permessage-deflate; client_max_window_bits\r\n" ++
    "\r\n";

test "a browser's upgrade request is read and answered 101 with its accept key, and no extension is agreed" {
    const end = (try handshake.headEnd(chrome_request)).?;
    try expectEqual(chrome_request.len, end);
    const request = try handshake.parseRequest(chrome_request[0..end]);
    try expectEqualStrings("/", request.path);
    try expectEqualStrings("dGhlIHNhbXBsZSBub25jZQ==", request.key);
    var out: [256]u8 = undefined;
    const response = try handshake.writeResponse(&out, request.key);
    try expect(std.mem.startsWith(u8, response, "HTTP/1.1 101 Switching Protocols\r\n"));
    try expect(std.mem.indexOf(u8, response, "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n") != null);
    try expect(std.mem.indexOf(u8, response, "Extensions") == null);
    try expect(std.mem.endsWith(u8, response, "\r\n\r\n"));
}

test "header names and the Connection list are read without regard to case" {
    const request_text = "GET /play HTTP/1.1\r\nhost: h\r\nCONNECTION: keep-alive, upgrade\r\nupgrade: WebSocket\r\nsec-websocket-version: 13\r\nsec-websocket-key:   dGhlIHNhbXBsZSBub25jZQ==  \r\n\r\n";
    const request = try handshake.parseRequest(request_text);
    try expectEqualStrings("/play", request.path);
    try expectEqualStrings("dGhlIHNhbXBsZSBub25jZQ==", request.key);
}

test "a request that is not a WebSocket upgrade is refused, and so is a head that never ends" {
    const key = "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n";
    try expectError(error.BadRequest, handshake.parseRequest("POST / HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n" ++ key ++ "\r\n"));
    try expectError(error.BadRequest, handshake.parseRequest("GET / HTTP/1.0\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n" ++ key ++ "\r\n"));
    try expectError(error.NotWebSocket, handshake.parseRequest("GET / HTTP/1.1\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n" ++ key ++ "\r\n"));
    try expectError(error.NotWebSocket, handshake.parseRequest("GET / HTTP/1.1\r\nUpgrade: websocket\r\nConnection: keep-alive\r\nSec-WebSocket-Version: 13\r\n" ++ key ++ "\r\n"));
    try expectError(error.BadVersion, handshake.parseRequest("GET / HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 8\r\n" ++ key ++ "\r\n"));
    try expectError(error.BadKey, handshake.parseRequest("GET / HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: c2hvcnQ=\r\n\r\n"));
    try expectError(error.BadKey, handshake.parseRequest("GET / HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n\r\n"));
    // No blank line in the first max_head bytes: never buffered further.
    var endless: [handshake.max_head + 10]u8 = @splat('a');
    try expectError(error.TooLong, handshake.headEnd(&endless));
    try expectEqual(@as(?usize, null), try handshake.headEnd("GET / HTTP/1.1\r\nHost: x\r\n"));
    // The refusal a browser reads.
    var out: [256]u8 = undefined;
    const refusal = try handshake.writeRefusal(&out, error.BadVersion);
    try expect(std.mem.startsWith(u8, refusal, "HTTP/1.1 426 "));
    try expect(std.mem.indexOf(u8, refusal, "Sec-WebSocket-Version: 13\r\n") != null);
    try expect(std.mem.startsWith(u8, try handshake.writeRefusal(&out, error.NotWebSocket), "HTTP/1.1 400 "));
}

test "a native joiner's request is one a host accepts, and the host's answer passes the joiner's check" {
    var out: [512]u8 = undefined;
    const key = "AQIDBAUGBwgJCgsMDQ4PEA==";
    const request_text = try handshake.writeRequest(&out, "127.0.0.1:4243", "/", key);
    const request = try handshake.parseRequest(request_text[0..(try handshake.headEnd(request_text)).?]);
    try expectEqualStrings(key, request.key);
    var answer: [256]u8 = undefined;
    const response = try handshake.writeResponse(&answer, request.key);
    try handshake.checkResponse(response, key);
    // Another key's answer, or a refusal, is not an upgrade.
    try expectError(error.BadAccept, handshake.checkResponse(response, "dGhlIHNhbXBsZSBub25jZQ=="));
    try expectError(error.Refused, handshake.checkResponse("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n", key));
    try expectError(error.Refused, handshake.checkResponse("SSH-2.0-OpenSSH_9.6\r\n\r\n", key));
}

test "a join URL: ws:// with a host, a port and a path; wss:// is secure; anything else is not one" {
    const plain = try handshake.parseUrl("ws://127.0.0.1:4243");
    try expect(!plain.secure);
    try expectEqualStrings("127.0.0.1", plain.host);
    try expectEqual(@as(u16, 4243), plain.port);
    try expectEqualStrings("/", plain.path);
    try expectEqualStrings("127.0.0.1:4243", plain.authority);
    const ipv6 = try handshake.parseUrl("ws://[::1]:80/game?room=2");
    try expectEqualStrings("::1", ipv6.host);
    try expectEqual(@as(u16, 80), ipv6.port);
    try expectEqualStrings("/game?room=2", ipv6.path);
    const named = try handshake.parseUrl("WS://play.example.com/robin");
    try expectEqual(@as(u16, 80), named.port);
    try expectEqualStrings("play.example.com", named.host);
    const secure = try handshake.parseUrl("wss://play.example.com");
    try expect(secure.secure);
    try expectEqual(@as(u16, 443), secure.port);
    try expectError(error.NotWebSocketUrl, handshake.parseUrl("http://127.0.0.1:4243"));
    try expectError(error.NotWebSocketUrl, handshake.parseUrl("127.0.0.1:4243"));
    try expectError(error.BadUrl, handshake.parseUrl("ws://"));
    try expectError(error.BadUrl, handshake.parseUrl("ws://host:99999"));
    try expectError(error.BadUrl, handshake.parseUrl("ws://host:"));
    try expectError(error.BadUrl, handshake.parseUrl("ws://[::1/"));
    try expectError(error.BadUrl, handshake.parseUrl("ws://ho st:80"));
    try expect(handshake.isWebSocketUrl("ws://x:1"));
    try expect(handshake.isWebSocketUrl("wss://x"));
    try expect(!handshake.isWebSocketUrl("127.0.0.1:4242"));
}
