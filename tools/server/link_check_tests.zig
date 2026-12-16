//! `server-link-check`'s scan, on made-up bytes (the real binaries are read by
//! `zig build server`).
const std = @import("std");
const link_check = @import("link_check.zig");

const testing = std.testing;

test "server link check: a binary with the server's names and no graphics code is clean" {
    const report = link_check.scan("\x7fELF\x00net.server.Slots.begin\x00ops.ops.Session.open\x00");
    try testing.expect(report.clean());
}

test "server link check: each library's name is found, and only at the start of a name" {
    const report = link_check.scan("\x00net.server.x\x00SDL_CreateWindow\x00dvui.box\x00the dvui.Window docs mention dvui. in text");
    try testing.expect(!report.clean());
    var found: std.ArrayList([]const u8) = .empty;
    defer found.deinit(testing.allocator);
    for (link_check.forbidden, report.found) |marker, hit| {
        if (hit) try found.append(testing.allocator, marker.library);
    }
    try testing.expectEqual(@as(usize, 2), found.items.len);
    try testing.expectEqualStrings("SDL3", found.items[0]);
    try testing.expectEqualStrings("dvui", found.items[1]);
}

test "server link check: the loader names count anywhere (they survive stripping)" {
    const report = link_check.scan("\x00net.server.x\x00/usr/lib/libvulkan.so.1");
    try testing.expect(report.found[3]);
    try testing.expectEqualStrings("wgpu-native", link_check.forbidden[3].library);
}

test "server link check: a binary with no names fails, since its silence proves nothing" {
    const report = link_check.scan("\x7fELF stripped bytes");
    try testing.expect(!report.named);
    try testing.expect(!report.clean());
    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try report.write(&writer, "zigame-server");
    try testing.expect(std.mem.indexOf(u8, writer.buffered(), "stripped") != null);
}

test "server link check: a Mach-O binary's names carry a leading underscore, and are read the same" {
    // macOS gives every symbol name an `_` (`_net.server.Slots.begin`), so a
    // check written against ELF names found no server there and failed the Mac's
    // `zig build test` (2026-12-09).
    const clean = link_check.scan("\xcf\xfa\xed\xfe\x00_net.server.Slots.begin\x00_ops.ops.Session.open\x00");
    try testing.expect(clean.named);
    try testing.expect(clean.clean());
    const dirty = link_check.scan("\x00_net.server.x\x00_SDL_CreateWindow\x00_wgpuCreateInstance\x00");
    try testing.expect(dirty.found[0]);
    try testing.expect(dirty.found[2]);
    try testing.expect(!dirty.clean());
}
