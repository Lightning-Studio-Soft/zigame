//! **The right one is named** (docs/TESTING.md → "Why is it slow?"), over
//! whole games on the exact card and clock of `frame_report_fixture.zig`. What
//! a frame goes to is told by its own name: a screen, a script's tables, a
//! project's native code. Where that is not known the report says so, and
//! names nobody who only stood there.
const std = @import("std");
const api = @import("api.zig");
const harness = @import("../harness/harness.zig");
const native_mod = @import("../native/native.zig");
const fixture_mod = @import("frame_report_fixture.zig");
const Session = @import("ops.zig").Session;

const Fixture = fixture_mod.Fixture;
const Card = fixture_mod.Card;
const report = harness.frame_report;
const testing = std.testing;
const allocator = std.testing.allocator;

const cube_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"gold\"}}";

fn script(comptime path: []const u8) []const u8 {
    return "{\"Transform\":{},\"Script\":{\"path\":\"" ++ path ++ "\"}}";
}

/// The game played in a window: each picture of it, then the step that closes
/// the frame.
fn playDrawn(fixture: *Fixture, frames: u32) !void {
    const session = fixture.session;
    for (0..frames) |_| {
        session.pictureBegins();
        var stats = try fixture.card.renderer().renderFrame(session, 64, 64);
        stats.ns = stats.encode_ns.?;
        session.noteRender(stats);
        try session.ops().step(1);
    }
}

/// The report of the game as a run, and as somebody plays it: both have to
/// name the same one.
pub fn bothWays(fixture: *Fixture, context: anytype, comptime check: fn (@TypeOf(context), *const report.Report) anyerror!void) !void {
    const session = fixture.session;
    try fixture.save();
    {
        const answer = try fixture.ask(.{ .frames = 70 });
        defer answer.deinit();
        errdefer say("a run", &answer.report);
        try check(context, &answer.report);
    }
    try session.ops().setPlayState(.playing);
    try playDrawn(fixture, 90);
    const answer = try session.ops().perfReport(allocator, .{});
    defer answer.deinit();
    errdefer say("as it plays", &answer.report);
    try check(context, &answer.report);
}

fn say(how: []const u8, found: *const report.Report) void {
    std.debug.print("\n{s}: {s}\n", .{ how, found.verdict });
    for (found.findings) |*finding| std.debug.print("  {t} {s}: {s} -> {s}\n", .{ finding.kind, finding.name, finding.what, finding.next });
}

pub fn expectSays(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) != null) return;
    std.debug.print("\"{s}\" is not in: {s}\n", .{ part, text });
    return error.NotSaid;
}

/// None of the processor's time is laid on `name`. (A model still has a row
/// for what it takes of the graphics card.)
fn expectNotBlamed(found: *const report.Report, name: []const u8) !void {
    for (found.findings) |*finding| {
        if (finding.side != .cpu) continue;
        for ([_][]const u8{ finding.name, finding.what, finding.next }) |text| {
            if (std.mem.indexOf(u8, text, name) != null) return error.NamedAllTheSame;
        }
    }
}

/// A screen of `things` things that lets the game go on: lines of text, in
/// panels of sixteen, which is as many as one takes.
fn writeScreen(fixture: *Fixture, comptime name: []const u8, things: usize) !void {
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    const out = &text.writer;
    try out.writeAll("{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Screen\",\"parent\":null,\"components\":{\"Screen\":{\"name\":\"" ++ name ++ "\",\"pauses_world\":false}}}");
    for (1..things) |id| try out.print(",{{\"id\":{d},\"name\":\"Thing {d}\",\"parent\":{d},\"components\":{s}}}", .{
        id,
        id,
        (id - 1) / 16,
        if (id * 16 + 1 < things) "{\"Panel\":{}}" else "{\"Text\":{\"text\":\"a line\"}}",
    });
    try out.writeAll("]}");
    try fixture.write("ui/" ++ name ++ ".json", text.written());
}

test "a screen that takes long to draw is named, and not the one cube behind it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try writeScreen(&fixture, "inventory", 570);
    try fixture.write("scripts/start.lua", "function on_start(self) zigame.ui.show(\"inventory\") end\n");
    _ = try fixture.spawn("Interface", "{\"Screens\":{\"screens\":[{\"name\":\"inventory\",\"path\":\"ui/inventory.json\"}]},\"Script\":{\"path\":\"scripts/start.lua\"}}");
    _ = try fixture.spawn("Statue", cube_json);
    try bothWays(&fixture, {}, struct {
        fn check(_: void, found: *const report.Report) !void {
            const first = found.culprit().?;
            try testing.expect(found.over);
            try testing.expectEqual(report.Kind.ui, first.kind);
            try testing.expectEqualStrings("inventory", first.name);
            // No entity of the scene is it.
            try testing.expectEqual(null, first.entity);
            // The screen itself and its lines, 80 µs each.
            try testing.expectApproxEqAbs(45.6, first.ms, 0.01);
            try expectSays(first.what, "The game's screens take 45.6 ms a frame, 45.6 ms of it to draw them: 570 things on the screens, all of inventory.");
            try expectSays(first.next, "Show fewer things at once on inventory: ");
            try expectNotBlamed(found, "Statue");
        }
    }.check);
}

test "over its memory budget, a game whose script keeps too much is told the script, not a small texture" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write("scripts/hoard.lua",
        \\kept = {}
        \\function on_start(self)
        \\  for number = 1, 40 do kept[number] = string.rep("x", 1048576) .. number end
        \\end
        \\
    );
    const hoard = try fixture.spawn("Hoard", comptime script("scripts/hoard.lua"));
    _ = try fixture.spawn("Dot", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"white\"},\"Material\":{\"base_color_texture\":\"assets/dot.png\"}}");
    fixture.card.side = 256;
    try fixture.session.ops().setPerfSettings("{\"memory_budget_mb\":32}");
    try bothWays(&fixture, hoard, struct {
        fn check(entity: api.Entity, found: *const report.Report) !void {
            const first = found.culprit().?;
            try testing.expectEqual(report.Side.memory, first.side);
            try testing.expectEqual(report.Kind.script, first.kind);
            try testing.expectEqualStrings("scripts/hoard.lua", first.name);
            try testing.expectEqual(@as(?u32, entity), first.entity);
            try expectSays(first.what, "The script scripts/hoard.lua on Hoard keeps 40 MB: ");
            try testing.expect(first.bytes > 39 << 20);
        }
    }.check);
}

test "thirty pictures a second owe two steps each: a game that cannot make both is too slow, whoever asks" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // 22.5 ms a step: 45 for each picture, and 33.3 are there.
    try fixture.write("scripts/crowd.lua", "function on_update(self, dt)\n  local sum = 0\n  for step = 1, 227000 do sum = sum + step end\nend\n");
    _ = try fixture.spawn("Crowd", comptime script("scripts/crowd.lua"));
    try fixture.session.ops().setPerfSettings("{\"budget_ms\":33.3}");
    try bothWays(&fixture, {}, struct {
        fn check(_: void, found: *const report.Report) !void {
            try testing.expect(found.over);
            try expectSays(found.verdict, "Too slow: a frame, which is 2 steps of the game, takes 45.5 ms on the CPU, and 30 pictures a second leave 33.3 ms.");
            try testing.expectEqualStrings("scripts/crowd.lua", found.culprit().?.name);
            try testing.expectApproxEqAbs(45, found.culprit().?.ms, 0.1);
        }
    }.check);

    const result = try fixture.session.ops().bench(allocator, .{ .frames = 40, .render_width = 64, .render_height = 64 });
    defer Session.freeBenchResult(allocator, result);
    try testing.expectEqual(api.Budget.frame, result.budgets[0].budget);
    try testing.expect(result.budgets[0].over);
    try expectSays(result.budgets[0].says, "A frame, which is 2 steps of the game, takes 45.5 ms on the CPU");
}

test "of three hundred script files the slow one is named, though it ran last" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const files = 300;
    for (0..files) |number| {
        var path_buffer: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "scripts/unit_{d:0>3}.lua", .{number});
        const loops: u32 = if (number + 1 == files) 150_000 else 10;
        var source_buffer: [160]u8 = undefined;
        try fixture.write(path, try std.fmt.bufPrint(&source_buffer, "function on_update(self, dt)\n  local sum = 0\n  for step = 1, {d} do sum = sum + step end\nend\n", .{loops}));
        var name_buffer: [32]u8 = undefined;
        var json_buffer: [128]u8 = undefined;
        _ = try fixture.spawn(
            try std.fmt.bufPrint(&name_buffer, "Unit {d}", .{number}),
            try std.fmt.bufPrint(&json_buffer, "{{\"Transform\":{{}},\"Script\":{{\"path\":\"{s}\"}}}}", .{path}),
        );
    }
    try bothWays(&fixture, {}, struct {
        fn check(_: void, found: *const report.Report) !void {
            const first = found.culprit().?;
            try testing.expectEqualStrings("scripts/unit_299.lua", first.name);
            try testing.expectApproxEqAbs(15, first.ms, 0.1);
            try expectSays(first.what, "The script scripts/unit_299.lua on Unit 299 takes ");
            // And the table under it is all of them, not the first few.
            const scripts = for (found.systems) |*row| {
                if (std.mem.eql(u8, row.name, "scripts")) break row;
            } else return error.NoScripts;
            try testing.expectEqualStrings("scripts/unit_299.lua", scripts.rows[0].name);
            var told_ms: f64 = 0;
            for (scripts.rows) |*row| told_ms += row.ms.?;
            try testing.expectApproxEqAbs(scripts.ms.?, told_ms, 0.05);
        }
    }.check);
    // A run finds its line too, behind the lines of all the files before it.
    const answer = try fixture.ask(.{ .frames = 10 });
    defer answer.deinit();
    errdefer say("a run", &answer.report);
    const line = answer.report.culprit().?.line orelse return error.NoLine;
    try testing.expectEqualStrings("scripts/unit_299.lua", line.path);
    try testing.expectEqual(3, line.line);
}

/// A project's own code, compiled into this test: what it takes of the exact
/// clock is set here.
const grinder = struct {
    var card: ?*Card = null;
    var each_step_ns: u64 = 0;
    /// Once, in the step after it is set.
    var once_ns: u64 = 0;

    fn grind(_: *native_mod.sdk.Context) error{}!void {
        const on = card orelse return;
        on.spent_ns += each_step_ns + once_ns;
        once_ns = 0;
    }

    fn idle(_: *native_mod.sdk.Context) error{}!void {}

    const project = struct {
        pub const systems = .{ native_mod.sdk.system("scoring", idle), native_mod.sdk.system("pathfinding", grind) };
    };

    fn install(fixture: *Fixture) !void {
        const session = fixture.session;
        const code = try native_mod.Native.createFor(allocator, testing.io, fixture.root, .build);
        errdefer code.destroy();
        try code.installLinked(&session.world, &session.registry, native_mod.sdk.moduleEntry(project));
        session.native = code;
        card = fixture.card;
        each_step_ns = 0;
        once_ns = 0;
    }

    fn leave() void {
        card = null;
    }
};

test "a project's own native code is told by its system's name, never as fewer Movers" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try grinder.install(&fixture);
    defer grinder.leave();
    for (0..40) |_| _ = try fixture.spawn("Lift", "{\"Transform\":{},\"Mover\":{\"mode\":\"oscillate\"}}");
    try session.keepFrames();
    fixture.card.session = session;
    grinder.each_step_ns = 20 * std.time.ns_per_ms;
    try session.ops().setPlayState(.playing);
    try session.ops().step(90);
    const answer = try session.ops().perfReport(allocator, .{});
    defer answer.deinit();
    const found = &answer.report;
    errdefer say("native code", found);
    const first = found.culprit().?;
    try testing.expect(found.over);
    try testing.expectEqual(report.Kind.native, first.kind);
    try testing.expectEqualStrings("pathfinding", first.name);
    try testing.expectApproxEqAbs(20, first.ms, 0.001);
    try testing.expectEqualStrings("The native system pathfinding takes 20.0 ms a frame.", first.what);
    try expectSays(first.next, "Do less in the native system pathfinding every frame");
    try expectNotBlamed(found, "Mover");
    try expectNotBlamed(found, "Lift");
    // In the table it is a row of the slice it runs in.
    const behaviours = for (found.systems) |*row| {
        if (std.mem.eql(u8, row.name, "behaviours")) break row;
    } else return error.NoBehaviours;
    try testing.expectEqualStrings("native system pathfinding", behaviours.rows[0].name);
    try testing.expectApproxEqAbs(20, behaviours.rows[0].ms.?, 0.001);
}

/// Things that are all the processor makes for a picture, enough of them to
/// be over the budget, and what is said of them.
const Made = struct {
    name: []const u8,
    copies: u32,
    json: []const u8,
    kind: report.Kind,
    row: []const u8,
    what: []const u8,
    next: []const u8,
};

const made_for_pictures = [_]Made{
    .{
        .name = "Lake",
        .copies = 3,
        .json = "{\"Transform\":{},\"Water\":{\"resolution\":256}}",
        .kind = .water,
        .row = "waves of the water",
        .what = "The waves of the water take 19.7 ms of the CPU a frame: 196,608 points, all of Lake.",
        .next = "Lower `resolution` on the Water of Lake: half of it is a quarter of the points.",
    },
    .{
        .name = "Fountain",
        .copies = 2,
        .json = "{\"Transform\":{},\"ParticleEmitter\":{\"rate\":0,\"burst\":1000,\"max_particles\":1000,\"lifetime\":60}}",
        .kind = .particles,
        .row = "drawing the particles",
        .what = "Drawing the particles takes 20.0 ms of the CPU a frame: 2,000 particles, all of Fountain.",
        .next = "Lower `rate` or `max_particles` on the ParticleEmitter of Fountain, or set its `simulation` to gpu: then the graphics card moves and draws them.",
    },
    .{
        .name = "Zombie",
        .copies = 100,
        .json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\",\"cast_shadows\":false},\"Animator\":{}}",
        .kind = .animation,
        .row = "posing the models",
        .what = "Posing the models takes 20.0 ms of the CPU a frame: 100 models, all of Zombie.",
        .next = "Hide Zombie while far away (a Lod with `cull_distance`), or give the model fewer bones: each one is posed again for every picture it is in.",
    },
    .{
        .name = "Coin",
        .copies = 500,
        .json = "{\"Transform\":{},\"Sprite\":{}}",
        .kind = .sprites,
        .row = "sprites",
        .what = "The sprites take 20.0 ms of the CPU a frame: 500 sprites and tiles, all of Coin.",
        .next = "Have less of Coin in the picture: take out what is far away or done, or bring the camera nearer.",
    },
};

test "a game the graphics card is slow with has the project's resolution as a step, until it draws fewer pixels" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    for (0..6) |index| {
        var name: [16]u8 = undefined;
        _ = try fixture.spawn(try std.fmt.bufPrint(&name, "Pane {d}", .{index + 1}), "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"white\",\"cast_shadows\":false},\"Material\":{\"alpha\":0.5}}");
    }
    try bothWays(&fixture, {}, struct {
        fn check(_: void, found: *const report.Report) !void {
            try testing.expect(found.over);
            // What the panes are can be changed first.
            try testing.expectEqualStrings("Pane", report.stemOf(found.findings[0].name));
            try testing.expectEqual(report.Kind.resolution, found.findings[1].kind);
            try expectSays(found.findings[1].next, "Set `scale` to 0.67 in the project's `rendering.resolution`");
            try testing.expect(found.findings[1].ms > 16.6);
        }
    }.check);

    const session = fixture.session;
    try session.ops().setPlayState(.stopped);
    const none = struct {
        fn check(_: void, found: *const report.Report) !void {
            try testing.expect(found.over);
            for (found.findings) |*finding| try testing.expect(finding.kind != .resolution);
        }
    }.check;
    // It has fewer, or its windows say how many.
    fixture.card.scene = .{ .across = 0.5, .down = 0.5 };
    try bothWays(&fixture, {}, none);
    fixture.card.scene = .{};
    try session.ops().setPlayState(.stopped);
    try session.ops().setRenderingSettings("{\"resolution\":{\"frame_rate\":60}}");
    try bothWays(&fixture, {}, none);
}

test "what the processor makes for a picture is told by its name, with whose it is and what to set" {
    for (&made_for_pictures) |*made| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        for (0..made.copies) |index| {
            var name: [32]u8 = undefined;
            _ = try fixture.spawn(try std.fmt.bufPrint(&name, "{s} {d}", .{ made.name, index + 1 }), made.json);
        }
        try bothWays(&fixture, made, struct {
            fn check(expected: *const Made, found: *const report.Report) !void {
                try testing.expect(found.over);
                const first = found.culprit().?;
                try testing.expectEqualStrings(expected.what, first.what);
                try testing.expectEqualStrings(expected.next, first.next);
                try testing.expectEqual(expected.kind, first.kind);
                try testing.expectStringEndsWith(first.name, expected.row);
                // What is left of the picture is told as that.
                for (found.findings[1..]) |*finding| {
                    if (finding.kind == .draw_calls) try testing.expectStringStartsWith(finding.what, "Making the rest of the picture takes 0.50 ms of the CPU a frame");
                }
                const drawing = for (found.systems) |*row| {
                    if (std.mem.eql(u8, row.name, "drawing")) break row;
                } else return error.NoRow;
                try testing.expectApproxEqAbs(first.ms + 0.5, drawing.ms.?, 0.01);
                try testing.expectEqual(1, drawing.rows.len);
                try testing.expectEqualStrings(expected.row, drawing.rows[0].name);
                try testing.expectEqual(first.ms, drawing.rows[0].ms.?);
            }
        }.check);
    }
}

test "a frame that native code held up is told with the system's name" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try grinder.install(&fixture);
    defer grinder.leave();
    try session.keepFrames();
    fixture.card.session = session;
    grinder.each_step_ns = std.time.ns_per_ms;
    try session.ops().setPlayState(.playing);
    try session.ops().step(100);
    grinder.once_ns = 60 * std.time.ns_per_ms;
    try session.ops().step(30);
    const answer = try session.ops().perfReport(allocator, .{ .only_look = true });
    defer answer.deinit();
    errdefer say("a long step", &answer.report);
    try testing.expectEqual(1, answer.report.hitches.list.len);
    const long = &answer.report.hitches.list[0];
    try testing.expectEqual(100, long.frame);
    try expectSays(long.cause, "the native system pathfinding took ");
    // Opened by its number, it says so again.
    const opened = try session.ops().perfReport(allocator, .{ .frame = 100 });
    defer opened.deinit();
    try expectSays(opened.report.culprit().?.what, "the native system pathfinding took ");
}

test "what runs inside a system's slice is timed for itself, and only where there is any" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    // Every look at the clock takes a millisecond: what is timed took one.
    fixture.card.look_ns = std.time.ns_per_ms;
    fixture.card.session = session;
    try session.ops().setPlayState(.playing);
    try session.ops().step(3);
    try testing.expectEqual(0, session.parts.rows.items.len);
    try session.ops().setPlayState(.stopped);

    _ = try fixture.spawn("Ring", "{\"Transform\":{},\"FightStage\":{}}");
    _ = try fixture.spawn("Lift", "{\"Transform\":{},\"Mover\":{\"mode\":\"oscillate\"}}");
    _ = try fixture.spawn("Coin", "{\"Transform\":{},\"Spinner\":{}}");
    _ = try fixture.spawn("Flag", "{\"Transform\":{},\"Cloth\":{\"cols\":4,\"rows\":4}}");
    _ = try fixture.spawn("Score", "{\"Transform\":{},\"Label\":{\"text\":\"0\"}}");
    _ = try fixture.spawn("Guard", "{\"Transform\":{},\"NavAgent\":{\"points\":[{\"position\":[4,0,4]}]}}");
    _ = try fixture.spawn("Hearth", "{\"Transform\":{},\"Effect\":{\"effect\":\"fire\"}}");
    try session.ops().setPlayState(.playing);
    try session.ops().step(3);
    var timed: std.EnumSet(harness.parts.Kind) = .empty;
    for (session.parts.rows.items) |*part| {
        errdefer std.debug.print("{t}: {d:.3} ms\n", .{ part.kind, session.parts.ms(part) });
        timed.insert(part.kind);
        try testing.expect(session.parts.ms(part) >= 1);
    }
    try testing.expectEqual(std.EnumSet(harness.parts.Kind).initMany(&.{ .fights, .movers, .navigation, .effects, .spinners, .cloth, .texts }), timed);

    // The report has the fights by their name, with whose they are.
    const answer = try session.ops().perfReport(allocator, .{ .only_look = true });
    defer answer.deinit();
    errdefer say("a fight", &answer.report);
    const fights = for (answer.report.findings) |*finding| {
        if (finding.kind == .fight) break finding;
    } else return error.NoFights;
    try expectSays(fights.what, "The fights take ");
    try expectSays(fights.what, " ms a frame: 1 FightStage, all of Ring.");
}

test "the effects that play are told by their files" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    fixture.card.look_ns = std.time.ns_per_ms;
    fixture.card.session = session;
    for ([_][]const u8{ "Hearth", "Torch" }) |name| _ = try fixture.spawn(name, "{\"Transform\":{},\"Effect\":{\"effect\":\"fire\"}}");
    _ = try fixture.spawn("Chimney", "{\"Transform\":{},\"Effect\":{\"effect\":\"smoke\"}}");
    try session.ops().setPlayState(.playing);
    try session.ops().step(3);
    const answer = try session.ops().perfReport(allocator, .{ .only_look = true });
    defer answer.deinit();
    errdefer say("effects", &answer.report);
    const effects = for (answer.report.findings) |*finding| {
        if (finding.kind == .effect_file) break finding;
    } else return error.NoEffects;
    try expectSays(effects.what, "The effects take ");
    try expectSays(effects.what, " ms a frame: 3 effects, the most of fire (2).");
    try expectSays(effects.next, "Play fewer of fire at once");
}
