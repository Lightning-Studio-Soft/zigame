//! **Many `.blend` files at once** (`blender_background.Jobs.artChanged`;
//! docs/ASSETS.md → "Side by side"): a merge, an undo or a `git pull` brings a
//! folder of them in one go. With the fake Blender HELD (`gate23/fixture.zig`),
//! so what waits for what is counted in processes, never in seconds:
//!
//! - reporting them all returns while Blender still works, and no process runs
//!   on the frame: not even `blender --version`;
//! - they are exported side by side; a file saved twice before its turn once,
//!   one saved while it is exported once more;
//! - closing ends the exports under way, and those and the ones still waiting
//!   are made the next time the project opens.
const std = @import("std");
const fixture = @import("gate23/fixture.zig");
const art_ops = @import("art_ops.zig");
const ops_mod = @import("ops.zig");
const Machine = @import("blender_background_tests.zig").Machine;
const Patience = @import("../harness/patience.zig").Patience;

const Session = ops_mod.Session;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn pathIn(machine: *const Machine, relative: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ machine.project, relative });
}

fn writeBlend(machine: *const Machine, relative: []const u8, data: []const u8) !void {
    const path = try pathIn(machine, relative);
    defer allocator.free(path);
    try Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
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

/// Until the fake was started for `needle`, the frame going on meanwhile.
fn untilStarted(machine: *const Machine, needle: []const u8) !void {
    var patience: Patience = .start(io, "Blender to start");
    while (try calls(machine, needle) == 0) {
        _ = patience.due();
        machine.session.blender_jobs.step(machine.session);
        std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
    }
}

const blend = "BLENDER-v502 (a stand-in)";
const sources = [_][]const u8{ "art/pine.blend", "art/rock.blend", "art/lantern.blend" };
const twins = [_][]const u8{ "assets/models/pine.glb", "assets/models/rock.glb", "assets/models/lantern.glb" };

/// A machine whose session exports what is saved beside the frame, `at_once` at a time.
fn openMachine(name: []const u8, at_once: u32) !Machine {
    const machine = try Machine.init(name);
    machine.session.blender_host.synchronous_exports = false;
    machine.session.blender_host.at_once = at_once;
    machine.session.blender_jobs.host_steps = true;
    return machine;
}

test "art export: three .blend files that arrive together hold the frame for no Blender, and are exported side by side" {
    var machine = try openMachine("together", 8);
    defer machine.deinit();
    const session = machine.session;
    for (sources) |source| try writeBlend(&machine, source, blend);
    try fixture.hold(allocator, machine.bin);

    for (sources) |source| art_ops.onArtChanged(session, source, .created);
    // Back on the frame with every Blender held: nothing waited for one, and
    // nothing was asked its version here.
    for (twins) |twin| try expect(!exists(&machine, twin));
    try expectEqual(@as(usize, 0), try calls(&machine, "--version"));
    // All three work before the first is let go.
    for ([_][]const u8{ "pine.blend", "rock.blend", "lantern.blend" }) |name| try untilStarted(&machine, name);
    for (twins) |twin| try expect(!exists(&machine, twin));

    try fixture.release(allocator, machine.bin);
    session.blender_jobs.finishAll(session);
    for (twins) |twin| try expect(exists(&machine, twin));
}

test "art export: a .blend saved again before its turn is exported once, and once more when it was already being exported" {
    var machine = try openMachine("again", 1);
    defer machine.deinit();
    const session = machine.session;
    for (sources[0..2]) |source| try writeBlend(&machine, source, blend);
    try fixture.hold(allocator, machine.bin);

    art_ops.onArtChanged(session, "art/pine.blend", .modified);
    try untilStarted(&machine, "pine.blend");
    // Pine is being exported; rock waits, saved three times.
    for (0..3) |_| art_ops.onArtChanged(session, "art/rock.blend", .modified);
    try writeBlend(&machine, "art/pine.blend", "BLENDER-v502 (a taller stand-in)");
    for (0..2) |_| art_ops.onArtChanged(session, "art/pine.blend", .modified);

    try fixture.release(allocator, machine.bin);
    session.blender_jobs.finishAll(session);
    try expectEqual(@as(usize, 2), try calls(&machine, "pine.blend"));
    try expectEqual(@as(usize, 1), try calls(&machine, "rock.blend"));
    // Told once more about a file that did not change since: nothing to do.
    art_ops.onArtChanged(session, "art/pine.blend", .modified);
    try expectEqual(@as(usize, 0), session.blender_jobs.list.items.len);
}

test "art export: closing ends the exports, and the next session of the project makes them" {
    var machine = try openMachine("closing", 1);
    defer machine.deinit();
    for (sources) |source| try writeBlend(&machine, source, blend);
    try fixture.hold(allocator, machine.bin);
    for (sources) |source| art_ops.onArtChanged(machine.session, source, .created);
    try untilStarted(&machine, "pine.blend");

    // Closed with the first one held: it ends, held or not.
    const host = machine.session.blender_host;
    machine.session.deinit();
    for (twins) |twin| try expect(!exists(&machine, twin));
    machine.waitForJobFolders();
    try fixture.release(allocator, machine.bin);
    for (twins) |twin| try expect(!exists(&machine, twin));

    machine.session = try Session.open(allocator, io, machine.project);
    const session = machine.session;
    session.blender_host = host;
    _ = session.pump();
    try expectEqual(sources.len, session.blender_jobs.list.items.len);
    session.blender_jobs.finishAll(session);
    for (twins) |twin| try expect(exists(&machine, twin));
    // Made: the session after that has nothing left to do.
    try expect(!exists(&machine, ".zigame/blender/unexported.json"));
}
