//! **Many `.blend` files at once** (`art_ops.Exporter`; docs/ASSETS.md → "How
//! a job runs"): a merge, an undo or a `git pull` brings a folder of them in
//! one go. With the fake Blender HELD (`gate23/fixture.zig`), so what the
//! frame waits for is counted in processes, never in seconds:
//!
//! - reporting them all returns while the first export still works, and no
//!   process runs on the frame: not even `blender --version`;
//! - they are exported one after another, a file saved twice before its turn
//!   once;
//! - closing drops those still waiting.
const std = @import("std");
const fixture = @import("gate23/fixture.zig");
const art_ops = @import("art_ops.zig");
const Machine = @import("blender_background_tests.zig").Machine;

const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn pathIn(machine: *const Machine, relative: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ machine.project, relative });
}

fn writeBlend(machine: *const Machine, relative: []const u8) !void {
    const path = try pathIn(machine, relative);
    defer allocator.free(path);
    try Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "BLENDER-v502 (a stand-in)" });
}

fn exists(machine: *const Machine, relative: []const u8) bool {
    const path = pathIn(machine, relative) catch return false;
    defer allocator.free(path);
    Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// How many processes the fake was started as with `needle` in their arguments.
fn calls(machine: *const Machine, needle: []const u8) !usize {
    const text = try fixture.blenderCalls(allocator, machine.bin);
    defer allocator.free(text);
    var found: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, needle) != null) found += 1;
    }
    return found;
}

const sources = [_][]const u8{ "art/pine.blend", "art/rock.blend", "art/lantern.blend" };
const twins = [_][]const u8{ "assets/models/pine.glb", "assets/models/rock.glb", "assets/models/lantern.glb" };

test "art export: three .blend files that arrive together hold the frame for no Blender, and all three are exported" {
    var machine = try Machine.init("together");
    defer machine.deinit();
    const session = machine.session;
    session.blender_host.synchronous_exports = false;
    for (sources) |source| try writeBlend(&machine, source);
    try fixture.hold(allocator, machine.bin);

    for (sources) |source| art_ops.onArtChanged(session, source, .created);
    // Back on the frame with the first Blender still held: nothing waited for
    // it, and nothing was asked its version here.
    for (twins) |twin| try expect(!exists(&machine, twin));
    try expectEqual(@as(usize, 0), try calls(&machine, "--version"));
    try expectEqual(@as(usize, 0), try calls(&machine, "lantern.blend"));

    try fixture.release(allocator, machine.bin);
    session.art_exporter.join();
    for (twins) |twin| try expect(exists(&machine, twin));
}

test "art export: a .blend saved again before its turn is exported once, and once more when it was already being exported" {
    var machine = try Machine.init("again");
    defer machine.deinit();
    const session = machine.session;
    session.blender_host.synchronous_exports = false;
    for (sources[0..2]) |source| try writeBlend(&machine, source);
    try fixture.hold(allocator, machine.bin);

    art_ops.onArtChanged(session, "art/pine.blend", .modified);
    while (try calls(&machine, "pine.blend") == 0) std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
    // Pine is being exported; rock waits, saved three times.
    for (0..3) |_| art_ops.onArtChanged(session, "art/rock.blend", .modified);
    for (0..2) |_| art_ops.onArtChanged(session, "art/pine.blend", .modified);

    try fixture.release(allocator, machine.bin);
    session.art_exporter.join();
    try expectEqual(@as(usize, 2), try calls(&machine, "pine.blend"));
    try expectEqual(@as(usize, 1), try calls(&machine, "rock.blend"));
}

test "art export: closing finishes the export under way and drops the ones still waiting" {
    var machine = try Machine.init("closing");
    defer machine.deinit();
    const session = machine.session;
    session.blender_host.synchronous_exports = false;
    for (sources) |source| try writeBlend(&machine, source);
    try fixture.hold(allocator, machine.bin);
    for (sources) |source| art_ops.onArtChanged(session, source, .created);
    while (try calls(&machine, "pine.blend") == 0) std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};

    try expectEqual(@as(usize, 2), session.art_exporter.stop());
    try fixture.release(allocator, machine.bin);
    session.art_exporter.join();
    try expect(exists(&machine, twins[0]));
    try expect(!exists(&machine, twins[1]));
    try expect(!exists(&machine, twins[2]));
}
