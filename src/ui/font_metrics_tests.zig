const std = @import("std");
const font_metrics = @import("font_metrics.zig");
const bundled = @import("../project/bundled_fonts.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

test "the engine's own faces are as wide as their files say" {
    const sans = font_metrics.builtin(false, false);
    // Geist: A is 668 thousandths of an em, and AV is drawn 106 nearer.
    try expectApproxEqAbs(@as(f32, 66.8), sans.width("A", 100), 0.001);
    const apart = sans.width("A", 100) + sans.width("V", 100);
    try expectApproxEqAbs(apart - 10.6, sans.width("AV", 100), 0.001);
    try expect(font_metrics.builtin(false, true).width("Sword", 100) > sans.width("Sword", 100));
    // Steady digits, whatever they are, and a line box of 1.3 ems.
    const mono = font_metrics.builtin(true, false);
    try expectApproxEqAbs(mono.width("1111", 20), mono.width("8064", 20), 0.001);
    try expectApproxEqAbs(@as(f32, 26), sans.lineHeight(20), 0.001);
    try expectEqual(@as(f32, 20), sans.baseline(20));
    try expectEqual(@as(f32, 0), sans.width("", 20));
}

test "a project's own font is read from its file, kerning and all" {
    if (!bundled.carried) return error.SkipZigTest;
    for (bundled.all) |font| {
        const face = font_metrics.Face.init(font.ttf) orelse {
            std.debug.print("{s} was not read\n", .{font.name});
            return error.FontNotRead;
        };
        const metrics: font_metrics.Metrics = .{ .file = &face };
        // Every one of them has capitals and digits of a sane width.
        for ("ABMW0123") |letter| {
            const wide = metrics.width(&.{letter}, 100);
            try expect(wide > 10 and wide < 160);
        }
        try expect(metrics.lineHeight(100) > 80 and metrics.lineHeight(100) < 260);
    }
    const bebas = font_metrics.Face.init(bundled.find("Bebas Neue").?.ttf).?;
    const metrics: font_metrics.Metrics = .{ .file = &bebas };
    try expect(metrics.width("AV", 100) < metrics.width("A", 100) + metrics.width("V", 100) - 1);
    // A pixel font has none, and every one of its characters is as wide.
    const pixel = font_metrics.Face.init(bundled.find("Press Start 2P").?.ttf).?;
    try expectApproxEqAbs(@as(f32, 32), (font_metrics.Metrics{ .file = &pixel }).width("AV1.", 8), 0.001);
}

test "a character a face lacks is one box, and bytes that are no text are too" {
    const sans = font_metrics.builtin(false, false);
    const box = sans.width("\u{4E2D}", 100);
    try expectApproxEqAbs(@as(f32, 60), box, 0.001);
    try expectApproxEqAbs(sans.width("\u{FFFD}", 100), sans.width("\xFF", 100), 0.001);
    try expectEqual(@as(u8, 1), font_metrics.decode("\xC3").length);
    try expectEqual(@as(u21, 0xE9), font_metrics.decode("é!").codepoint);
}

test "a font cut short or scrambled is refused or measured, and never read past" {
    if (!bundled.carried) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const whole = bundled.find("Bebas Neue").?.ttf;
    var length: usize = 0;
    while (length < whole.len) : (length += whole.len / 97) {
        const cut = try allocator.dupe(u8, whole[0..length]);
        defer allocator.free(cut);
        const face = font_metrics.Face.init(cut) orelse continue;
        _ = (font_metrics.Metrics{ .file = &face }).width("Tomorrow, AVATAR To 0123", 20);
    }
    var random = std.Random.DefaultPrng.init(7);
    const scrambled = try allocator.dupe(u8, whole);
    defer allocator.free(scrambled);
    for (0..400) |_| {
        for (0..8) |_| scrambled[random.random().uintLessThan(usize, @min(whole.len, 6000))] = random.random().int(u8);
        const face = font_metrics.Face.init(scrambled) orelse {
            @memcpy(scrambled, whole);
            continue;
        };
        const wide = (font_metrics.Metrics{ .file = &face }).width("Tomorrow, AVATAR To 0123", 20);
        try expect(std.math.isFinite(wide));
    }
}
