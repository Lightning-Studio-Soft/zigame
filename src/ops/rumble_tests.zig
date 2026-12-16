//! **Rumble, through every door** (docs/PROJECT_FORMAT.md -> "Input map" ->
//! "Rumble", docs/TESTING.md -> "Event trace").
//!
//! A rumble is output a person feels and a test cannot, so the engine makes it
//! checkable the one way everything else is: each request — a `rumble`
//! reaction row, `zigame.input.rumble` in a script, the `rumble` op — is one
//! `rumble` row in the event trace, on the frame it was asked for, with the
//! values it asked for. The host's controllers are a seam
//! (`haptics.RecordingDevice` stands in for SDL here), which is what proves a
//! request is FORWARDED, and the digests at the end prove it never feeds back.
//!
//! Written before the wiring (2026-09-24): the first run failed every test
//! below for the reason its name gives.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const haptics = @import("../runtime/haptics.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A throwaway top-down project with its default scene loaded.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "top_down_2d", "Rumble", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.setHaptics(null);
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    fn find(self: *Fixture, name: []const u8) !Entity {
        return self.session.findEntityByName(name) orelse {
            std.debug.print("no entity called \"{s}\"\n", .{name});
            return error.NoSuchEntity;
        };
    }

    /// Every `rumble` row in the trace, oldest first. Caller frees.
    fn rumbles(self: *Fixture) ![]api.EventRecord {
        return self.ops().events(allocator, .{ .kind = "rumble", .max = 200 });
    }

    /// The frame of the first trace row of `kind` whose detail mentions `needle`.
    fn frameOf(self: *Fixture, kind: []const u8, needle: []const u8) !u64 {
        const list = try self.ops().events(allocator, .{ .kind = kind, .max = 500 });
        defer Session.freeEventRecords(allocator, list);
        for (list) |record| {
            if (std.mem.indexOf(u8, record.detail_json, needle) != null) return record.frame;
        }
        std.debug.print("no {s} row mentioning {s}\n", .{ kind, needle });
        return error.NoSuchEvent;
    }

    /// A Timer on `Game` that fires once after half a second and rumbles.
    fn armTimer(self: *Fixture, value: []const u8) !void {
        const game = try self.find("Game");
        const json = try std.fmt.allocPrint(allocator,
            \\{{"duration":0.5,"mode":"once","running":true,
            \\ "reactions":[{{"on":"timer","do":"rumble","value":"{s}"}}]}}
        , .{value});
        defer allocator.free(json);
        try self.ops().setComponent(.{ .entity = game, .component = "Timer", .fields_json = json });
    }
};

fn detailOf(record: api.EventRecord) !haptics.Detail {
    return haptics.parseDetail(record.detail_json) orelse {
        std.debug.print("not a rumble detail: {s}\n", .{record.detail_json});
        return error.BadDetail;
    };
}

// ─── A reaction row ────────────────────────────────────────────────────────

test "a rumble reaction row writes a rumble trace row with its values on the frame the timer fired" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.armTimer("0.8, 0.4, 0.3");

    try fixture.ops().setPlayState(.playing);
    try fixture.ops().step(20);
    {
        // The control: nothing has fired yet, so nothing has rumbled.
        const early = try fixture.rumbles();
        defer Session.freeEventRecords(allocator, early);
        try expectEqual(@as(usize, 0), early.len);
    }
    try fixture.ops().step(30);

    const rows = try fixture.rumbles();
    defer Session.freeEventRecords(allocator, rows);
    try expectEqual(@as(usize, 1), rows.len);
    // The row is on the frame the timer's own event is on — the reaction ran
    // in the same drain — and it is about the entity the row lives on.
    try expectEqual(try fixture.frameOf("script_event", "\"timer\""), rows[0].frame);
    try expectEqualStrings("Game", rows[0].entity_name);
    const detail = try detailOf(rows[0]);
    try expectEqual(@as(f32, 0.8), detail.low);
    try expectEqual(@as(f32, 0.4), detail.high);
    try expectEqual(@as(f32, 0.3), detail.seconds);
    try expectEqual(@as(?u8, null), detail.pad);
    try expectEqual(haptics.Source.reaction, detail.from);
    try expect(!detail.muted);
}

test "the host's controllers get the row's rumble, converted to motor levels, on every pad player 1 holds" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var pads: haptics.RecordingDevice = .{};
    fixture.session.setHaptics(pads.device());
    try fixture.armTimer("0.8, 0.4, 0.3");

    try fixture.ops().setPlayState(.playing);
    try fixture.ops().step(50);

    // Two fake pads, both player 1's today: one call each, SDL's own numbers.
    try expectEqual(@as(usize, 2), pads.slice().len);
    for (pads.slice(), 0..) |call, index| {
        try expectEqual(index, call.index);
        try expectEqual(haptics.Motors{ .low = 52428, .high = 26214, .duration_ms = 300 }, call.motors);
    }

    // Stop silences what is still rumbling: a zero call to every pad, so a
    // long rumble cannot outlive the game that asked for it.
    pads.clear();
    try fixture.ops().setPlayState(.stopped);
    try expectEqual(@as(usize, 2), pads.slice().len);
    for (pads.slice()) |call| try expectEqual(haptics.Motors{}, call.motors);
    // …once: a second Stop has nothing left to silence.
    pads.clear();
    try fixture.ops().setPlayState(.playing);
    try fixture.ops().setPlayState(.stopped);
    try expectEqual(@as(usize, 0), pads.slice().len);
}

// ─── A script ──────────────────────────────────────────────────────────────

test "zigame.input.rumble writes a rumble trace row about the script's entity on the frame it ran" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var pads: haptics.RecordingDevice = .{ .names = &.{"Only Pad"} };
    fixture.session.setHaptics(pads.device());
    try fixture.session.project.writeFile("scripts/buzz.lua",
        \\function on_update(self, dt)
        \\  self.state.frames = (self.state.frames or 0) + 1
        \\  if self.state.frames == 10 then
        \\    zigame.emit("buzz")
        \\    zigame.input.rumble(1, 0.25, 0.5)
        \\  end
        \\  if self.state.frames == 12 then
        \\    zigame.input.rumble(0.6)
        \\  end
        \\end
    );
    _ = try fixture.ops().spawn(.{ .name = "Buzzer", .components_json = "{\"Script\":{\"path\":\"scripts/buzz.lua\"}}" });

    try fixture.ops().setPlayState(.playing);
    try fixture.ops().step(20);

    const rows = try fixture.rumbles();
    defer Session.freeEventRecords(allocator, rows);
    try expectEqual(@as(usize, 2), rows.len);
    try expectEqual(try fixture.frameOf("script_event", "buzz"), rows[0].frame);
    try expectEqual(rows[0].frame + 2, rows[1].frame);
    try expectEqualStrings("Buzzer", rows[0].entity_name);
    const first = try detailOf(rows[0]);
    try expectEqual(@as(f32, 1), first.low);
    try expectEqual(@as(f32, 0.25), first.high);
    try expectEqual(@as(f32, 0.5), first.seconds);
    try expectEqual(haptics.Source.script, first.from);
    // One number is both motors, for the default duration.
    const second = try detailOf(rows[1]);
    try expectEqual(@as(f32, 0.6), second.low);
    try expectEqual(@as(f32, 0.6), second.high);
    try expectEqual(haptics.default_seconds, second.seconds);

    try expectEqual(@as(usize, 2), pads.slice().len);
    try expectEqual(haptics.Motors{ .low = 65535, .high = 16384, .duration_ms = 500 }, pads.slice()[0].motors);
    try expectEqual(@as(usize, 0), fixture.session.scriptErrors().len);
}

test "a script asking for an impossible rumble gets a script error naming the rule, and no row" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.session.project.writeFile("scripts/loud.lua",
        \\function on_update(self, dt)
        \\  zigame.input.rumble(2, 0.5, 0.5)
        \\end
    );
    _ = try fixture.ops().spawn(.{ .name = "Loud", .components_json = "{\"Script\":{\"path\":\"scripts/loud.lua\"}}" });
    try fixture.ops().setPlayState(.playing);
    try fixture.ops().step(2);
    const rows = try fixture.rumbles();
    defer Session.freeEventRecords(allocator, rows);
    try expectEqual(@as(usize, 0), rows.len);
    const errors = fixture.session.scriptErrors();
    try expect(errors.len >= 1);
    try expect(std.mem.indexOf(u8, errors[0].message, "low is a strength from 0 to 1") != null);
}

// ─── The op, the switch and the device ─────────────────────────────────────

test "the rumble op validates, records, and answers what it reached" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    // Headless: no device, so it reaches nothing — and is still in the trace.
    const alone = try fixture.ops().rumble(.{ .low = 0.3, .high = 0.9, .seconds = 1 });
    try expectEqual(@as(u8, 0), alone.connected);
    try expectEqual(@as(u8, 0), alone.delivered);
    try expect(!alone.muted);

    var pads: haptics.RecordingDevice = .{};
    fixture.session.setHaptics(pads.device());
    const everyone = try fixture.ops().rumble(.{});
    try expectEqual(@as(u8, 2), everyone.connected);
    try expectEqual(@as(u8, 2), everyone.delivered);
    pads.clear();
    const second = try fixture.ops().rumble(.{ .pad = 2, .low = 1, .high = 0, .seconds = 0.1 });
    try expectEqual(@as(u8, 1), second.delivered);
    try expectEqual(@as(usize, 1), pads.slice()[0].index);
    try expectEqual(haptics.Motors{ .low = 65535, .high = 0, .duration_ms = 100 }, pads.slice()[0].motors);
    const nobody = try fixture.ops().rumble(.{ .pad = 5 });
    try expectEqual(@as(u8, 0), nobody.delivered);

    // A request out of range is refused, and a refusal is not a row.
    try std.testing.expectError(error.InvalidField, fixture.ops().rumble(.{ .low = 1.5 }));
    try std.testing.expectError(error.InvalidField, fixture.ops().rumble(.{ .seconds = 11 }));
    try std.testing.expectError(error.InvalidField, fixture.ops().rumble(.{ .pad = 0 }));

    const rows = try fixture.rumbles();
    defer Session.freeEventRecords(allocator, rows);
    try expectEqual(@as(usize, 4), rows.len);
    const first = try detailOf(rows[0]);
    try expectEqual(@as(f32, 0.9), first.high);
    try expectEqual(haptics.Source.op, first.from);
    try expectEqual(@as(?u8, 2), (try detailOf(rows[2])).pad);
    // The op answers the frame its row carries, which is the stopped frame 0.
    try expectEqual(@as(u64, 0), second.frame);
}

test "input.haptics false mutes every door but every request is still a row" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var pads: haptics.RecordingDevice = .{};
    fixture.session.setHaptics(pads.device());

    // The switch is written through the same op a rebind uses, into
    // project.json, and read straight back.
    try fixture.ops().setInputMap(.{ .action = "", .haptics = false });
    const manifest = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(manifest);
    try expect(std.mem.indexOf(u8, manifest, "\"haptics\": false") != null);
    // …without losing an action: the defaults are still every one of them.
    const map = try fixture.ops().getInputMap(allocator);
    defer Session.freeInputMap(allocator, map);
    try expect(map.len >= 12);

    const muted = try fixture.ops().rumble(.{});
    try expect(muted.muted);
    try expectEqual(@as(u8, 0), muted.delivered);
    try fixture.armTimer("1");
    try fixture.ops().setPlayState(.playing);
    try fixture.ops().step(40);
    try expectEqual(@as(usize, 0), pads.slice().len);

    const rows = try fixture.rumbles();
    defer Session.freeEventRecords(allocator, rows);
    try expectEqual(@as(usize, 2), rows.len);
    for (rows) |row| try expect((try detailOf(row)).muted);

    // A scene load re-reads the file: still off. On again through the op.
    try fixture.ops().setPlayState(.stopped);
    try fixture.ops().loadScene("scenes/main.json");
    try expect((try fixture.ops().rumble(.{})).muted);
    try fixture.ops().setInputMap(.{ .action = "", .haptics = true });
    try expect(!(try fixture.ops().rumble(.{})).muted);
    try expectEqual(@as(usize, 2), pads.slice().len);
}

test "check refuses a rumble row whose value is not three numbers in range, and a haptics switch that is not a flag" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.armTimer("2, hard");
    try fixture.ops().saveScene("scenes/main.json");
    {
        const result = try fixture.ops().check(allocator);
        defer Session.freeCheckResult(allocator, result);
        var found = false;
        for (result.diagnostics) |diagnostic| {
            if (std.mem.indexOf(u8, diagnostic.message, "rumbles with \"2, hard\"") != null) found = true;
        }
        try expect(found);
        try expect(!result.ok);
    }
    try fixture.armTimer("1.5");
    try fixture.ops().saveScene("scenes/main.json");
    {
        const result = try fixture.ops().check(allocator);
        defer Session.freeCheckResult(allocator, result);
        var found = false;
        for (result.diagnostics) |diagnostic| {
            if (std.mem.indexOf(u8, diagnostic.message, "low is a strength from 0 to 1") != null) found = true;
        }
        try expect(found);
    }
    // The control: a good row is not a finding.
    try fixture.armTimer("1, 0.3, 0.5");
    try fixture.ops().saveScene("scenes/main.json");
    {
        const result = try fixture.ops().check(allocator);
        defer Session.freeCheckResult(allocator, result);
        for (result.diagnostics) |diagnostic| {
            try expect(std.mem.indexOf(u8, diagnostic.message, "rumble") == null);
        }
    }
    // `input.haptics` is a flag; anything else is an error by name.
    try fixture.session.project.setManifestKey(allocator, "input", "{\"haptics\": \"no\"}");
    {
        const result = try fixture.ops().check(allocator);
        defer Session.freeCheckResult(allocator, result);
        var found = false;
        for (result.diagnostics) |diagnostic| {
            if (std.mem.indexOf(u8, diagnostic.message, "input.haptics") != null) found = true;
        }
        try expect(found);
        try expect(!result.ok);
    }
}

// ─── Tests, benches and replays ────────────────────────────────────────────

test "t.rumbles() hands a play test the values, and a play test never shakes the person's pad" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var pads: haptics.RecordingDevice = .{};
    fixture.session.setHaptics(pads.device());
    try fixture.armTimer("0.8, 0.4, 0.3");
    try fixture.ops().saveScene("scenes/main.json");
    try fixture.session.project.writeFile("tests/rumble.lua",
        \\test("the timer rumbles once", function(t)
        \\  t.load("scenes/main.json")
        \\  t.step(40)
        \\  local rows = t.rumbles()
        \\  t.expect(#rows == 1, "one rumble, got " .. #rows)
        \\  t.expect_near(rows[1].low, 0.8, 0.0001, "low motor")
        \\  t.expect_near(rows[1].high, 0.4, 0.0001, "high motor")
        \\  t.expect_near(rows[1].seconds, 0.3, 0.0001, "seconds")
        \\  t.expect(rows[1].from == "reaction", "from a row")
        \\  t.expect(rows[1].pad == nil, "player 1")
        \\  t.expect(rows[1].name == "Game", "about Game")
        \\  t.expect(rows[1].frame == t.expect_event("rumble"), "the row's own frame")
        \\  t.expect(#t.rumbles{ since = rows[1].frame + 1 } == 0, "since filters")
        \\end)
    );
    // The template ships play tests of its own; this one is ours.
    const result = try fixture.ops().runTests(allocator, .{ .filter = "rumbles once" });
    defer Session.freeTestRunResult(allocator, result);
    for (result.cases) |case| {
        if (case.outcome == .failed) std.debug.print("{s}: {s}\n", .{ case.name, case.message });
    }
    try expectEqual(@as(u32, 1), result.passed);
    try expectEqual(@as(u32, 0), result.failed);
    // The test's rumble is in its trace, not in the person's hands.
    try expectEqual(@as(usize, 0), pads.slice().len);
    // …and the device is back afterwards.
    _ = try fixture.ops().rumble(.{});
    try expectEqual(@as(usize, 2), pads.slice().len);
}

/// Step `frames` from a fresh Play and collect every frame's digest.
fn digestsOf(fixture: *Fixture, frames: usize) ![]u64 {
    try fixture.ops().setPlayState(.stopped);
    try fixture.ops().setPlayState(.playing);
    const out = try allocator.alloc(u64, frames);
    errdefer allocator.free(out);
    for (out, 0..) |*digest, frame| {
        // Injected input, so the run is not a still life.
        if (frame == 5) try fixture.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 20 });
        try fixture.ops().step(1);
        digest.* = fixture.session.stateDigest();
    }
    return out;
}

test "rumble never feeds back: the digests are identical with a pad, without one and muted, and a replay reproduces" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // A timer that rumbles every 10 frames for the whole run.
    const game = try fixture.find("Game");
    try fixture.ops().setComponent(.{ .entity = game, .component = "Timer", .fields_json =
        \\{"duration":0.1666667,"mode":"repeat","running":true,
        \\ "reactions":[{"on":"timer","do":"rumble","value":"1, 1, 0.1"}]}
    });
    try fixture.ops().saveScene("scenes/main.json");
    const frames = 90;

    const bare = try digestsOf(&fixture, frames);
    defer allocator.free(bare);
    {
        const rows = try fixture.rumbles();
        defer Session.freeEventRecords(allocator, rows);
        try expect(rows.len >= 8);
    }

    var pads: haptics.RecordingDevice = .{};
    fixture.session.setHaptics(pads.device());
    const felt = try digestsOf(&fixture, frames);
    defer allocator.free(felt);
    try expect(pads.slice().len >= 16);
    try std.testing.expectEqualSlices(u64, bare, felt);

    try fixture.ops().setInputMap(.{ .action = "", .haptics = false });
    const muted = try digestsOf(&fixture, frames);
    defer allocator.free(muted);
    try std.testing.expectEqualSlices(u64, bare, muted);
    try fixture.ops().setInputMap(.{ .action = "", .haptics = true });

    // A recording of the run, with digest checkpoints, replays in a SECOND
    // session (no pad there at all) and agrees on every one of them.
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try text.writer.writeAll(
        \\{"zigame_replay":1,"project":"Rumble","scene":"scenes/main.json","seed":1,"step":0.016666668,"engine":"0.1.0"}
        \\{"frame":5,"kind":"action","name":"right","phase":"press","frames":20}
        \\
    );
    // `bare[n]` is the digest AFTER stepping frame n, which a replay reads
    // before stepping frame n + 1.
    for ([_]usize{ 10, 40, 80 }) |frame| {
        try text.writer.print("{{\"frame\":{d},\"digest\":\"{x:0>16}\"}}\n", .{ frame + 1, bare[frame] });
    }
    try fixture.session.project.writeFile("replays/rumble.replay", text.written());
    const replayed = try fixture.ops().replay(allocator, .{ .path = "replays/rumble.replay" });
    defer Session.freeReplayResult(allocator, replayed);
    if (replayed.diverged_frame) |frame| std.debug.print("replay diverged at frame {d}\n", .{frame});
    try expect(replayed.reproduced());
}

test "the project guide the agent reads names zigame.input.rumble beside the other input calls" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const guide = try fixture.session.project.readFile(allocator, ".claude/CLAUDE.md", 1 << 20);
    defer allocator.free(guide);
    try expect(std.mem.indexOf(u8, guide, "zigame.input.down/pressed/released/axis/rumble") != null);
}
