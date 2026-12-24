//! What `zigame build` says of the artefacts it made.
const std = @import("std");
const build_commands = @import("build_commands.zig");
const Item = @import("../package/platform_tools.zig").Item;

const expectEqualStrings = std.testing.expectEqualStrings;

fn expectPrinted(wanted: []const u8, item: Item, updates: bool) !void {
    var buffer: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try build_commands.printArtefact(&out, &item, updates);
    try expectEqualStrings(wanted, out.buffered());
}

test "a Mac app built with --update is said not to update itself, with what to do instead" {
    var app = "dist/Moon.app".*;
    var image = "dist/Moon.dmg".*;
    const mac: Item = .{ .artefact = .mac_app, .target = .macos_aarch64, .written = &app, .finished = &image, .state = .finished };
    try expectPrinted("mac app: dist/Moon.app\n  hdiutil: dist/Moon.dmg\n", mac, false);
    try expectPrinted(
        \\mac app: dist/Moon.app
        \\  this app does not update itself: macOS may refuse to open an app that an update wrote into. Put each new version where players download it
        \\  hdiutil: dist/Moon.dmg
        \\
    , mac, true);

    // A Linux tarball holds the folder, which does.
    var tarball = "dist/Moon-linux-x86_64.tar.gz".*;
    try expectPrinted("linux: dist/Moon-linux-x86_64.tar.gz\n", .{ .artefact = .targz, .target = .linux_x86_64, .written = &tarball, .state = .tool_missing }, true);
}
