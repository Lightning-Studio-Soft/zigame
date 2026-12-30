//! The frame report's judgement and its sentences, on numbers made up for
//! each case (docs/TESTING.md → "Why is it slow?"). The scenes slowed on
//! purpose are in `gpu/frame_report_scene_tests.zig`.
const std = @import("std");
const report = @import("frame_report.zig");
const words = @import("frame_report_words.zig");
const parts = @import("parts.zig");
const memory_report = @import("memory_report.zig");
const perf = @import("perf.zig");

const testing = std.testing;

fn textOf(arena: std.mem.Allocator, facts: *const report.Facts) ![]const u8 {
    const found = try report.judge(arena, facts);
    var out: std.Io.Writer.Allocating = .init(arena);
    try report.writeText(&out.writer, &found);
    return out.written();
}

/// The first three lines: what a person and an agent read before anything else.
fn expectStart(expected: []const u8, facts: *const report.Facts) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const text = try textOf(arena_state.allocator(), facts);
    var end: usize = 0;
    for (0..3) |_| end = (std.mem.findScalarPos(u8, text, end, '\n') orelse text.len) + 1;
    try testing.expectEqualStrings(expected, text[0..end]);
}

const level_hitch: report.Hitch = .{
    .frame = 5210,
    .ms = 84.2,
    .usual_ms = 7,
    .seconds_ago = 12,
    .cause = "scenes/level2.json was loaded",
    .next = "Open scenes/level2.json behind a fade.",
};

/// Who holds the most, as the memory's own report tells it.
const sky: memory_report.Finding = .{
    .kind = .textures,
    .name = "assets/sky.png",
    .entity = 9,
    .room = .{ .card = 1 << 30 },
    .what = "The texture assets/sky.png on Dome takes 1024 MB of the graphics card's memory.",
    .next = "Make assets/sky.png 4096 x 4096.",
};

/// Fast enough, with what is given to have stood out.
fn stuttering(hitches: []const report.Hitch) report.Facts {
    return .{
        .budget_ms = 16.6,
        .frames = 60,
        .tick_ms = 4,
        .draw_ms = 3,
        .gpu_ms = 5,
        .systems = &.{.{ .system = .physics, .ms = 3 }},
        .hitches = .{ .list = hitches, .seconds = 241 },
    };
}

test "frame report: a game that is fast but for a few frames is told that it stutters, and at what" {
    var small = level_hitch;
    small.frame = 90;
    small.ms = 40;
    try expectStart(
        \\It stutters: 2 times in the last 4 minutes a frame took much longer than the usual 7.0 ms, up to 84.2 ms.
        \\Frame 5210, 12 seconds ago, took 84.2 ms where 7.0 is usual: scenes/level2.json was loaded.
        \\Next: Open scenes/level2.json behind a fade.
        \\
    , &stuttering(&.{ level_hitch, small }));
    try expectStart(
        \\It stuttered once in the last 4 minutes: a frame took 84.2 ms, and 7.0 is usual.
        \\Frame 5210, 12 seconds ago, took 84.2 ms where 7.0 is usual: scenes/level2.json was loaded.
        \\Next: Open scenes/level2.json behind a fade.
        \\
    , &stuttering(&.{level_hitch}));
}

test "frame report: what nobody saw, nobody played through or the game did not do is no stutter" {
    var short = level_hitch;
    short.ms = 20;
    var first = level_hitch;
    first.at_start = true;
    var computer = level_hitch;
    computer.ours = false;
    try expectStart(
        \\Fast enough: a frame takes 7.0 ms on the CPU and 5.0 ms on the GPU, and 60 pictures a second leave 16.6 ms.
        \\Physics takes 3.0 ms a frame.
        \\Nothing has to be done.
        \\
    , &stuttering(&.{ short, first, computer }));
}

test "frame report: a stutter that would not be seen without other programs is theirs" {
    var shared = level_hitch;
    // Of 84.2 ms its own are 34.2, a little over two pictures' time; then 32.2.
    shared.others_ms = 50;
    const one: report.Hitches = .{ .list = &.{shared} };
    try testing.expectEqual(1, report.seenHitches(&one, 16.6).times);
    shared.others_ms = 52;
    var held = level_hitch;
    held.ours = false;
    held.others_ms = 90;
    held.ms = 95;
    const two: report.Hitches = .{ .list = &.{ shared, held } };
    const seen = report.seenHitches(&two, 16.6);
    try testing.expectEqual(report.Seen{ .held_up = 2, .held_up_ms = 95 }, seen);
}

test "frame report: what the game had no part in is told apart, after its own" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const held: report.Hitch = .{ .frame = 90, .ms = 182, .usual_ms = 7, .others_ms = 170, .ours = false, .cause = "other programs had the processor for 170 ms of it", .next = "Nothing in the game." };
    const start: report.Hitch = .{ .frame = 0, .ms = 310, .usual_ms = 7, .at_start = true, .cause = "Play began", .next = "Nothing." };
    const held_ones: [7]report.Hitch = @splat(held);
    const facts = stuttering(&([_]report.Hitch{ level_hitch, start } ++ held_ones));
    const text = try textOf(arena, &facts);
    const from = std.mem.find(u8, text, "\nFrames much longer").?;
    try testing.expectEqualStrings(
        \\
        \\Frames much longer than the ones before them, the worst first and the first after Play last:
        \\    84.2  frame 5210  scenes/level2.json was loaded
        \\   310.0  frame 0     Play began
        \\
        \\Held up by what else this computer did:
        \\   182.0  frame 90  other programs had the processor for 170 ms of it
        \\   182.0  frame 90  other programs had the processor for 170 ms of it
        \\   182.0  frame 90  other programs had the processor for 170 ms of it
        \\  and 4 more
        \\
    , text[from..std.mem.find(u8, text, "\nCPU").?]);

    var json: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &json.writer };
    try out.beginObject();
    try report.writeJson(&out, arena, &try report.judge(arena, &facts), .{ .findings = 0 });
    try out.endObject();
    try testing.expect(std.mem.indexOf(u8, json.written(), "\"hitches\":{\"count\":9,\"held_up\":7,\"in_seconds\":241,\"worst_frames\":[5210,0,90,90,90]}") != null);
}

test "frame report: a long list of stutters is cut, and says how many there are" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const all: [30]report.Hitch = @splat(level_hitch);
    var facts = stuttering(&all);
    facts.hitches.more = true;
    const found = try report.judge(arena, &facts);
    try testing.expectStringStartsWith(found.verdict, "It stutters: at least 30 times in the last 4 minutes a frame took");
    const text = try textOf(arena, &facts);
    try testing.expectEqual(10, std.mem.count(u8, text, "\n    84.2  frame 5210  "));
    try testing.expect(std.mem.indexOf(u8, text, "\n  and 20 more\n") != null);
    // An answer has twenty of them, a file as many as it is told to.
    for ([_]report.JsonOptions{ .{ .tables = true }, .{ .tables = true, .hitches = 128 } }, [_]usize{ 20, 30 }) |options, told| {
        var json: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &json.writer };
        try out.beginObject();
        try report.writeJson(&out, arena, &found, options);
        try out.endObject();
        try testing.expect(std.mem.indexOf(u8, json.written(), "\"hitches\":{\"count\":30,\"more\":true,\"in_seconds\":241,\"worst\":[") != null);
        try testing.expectEqual(told, std.mem.count(u8, json.written(), "{\"frame\":5210,"));
    }
}

/// A game that goes on, `others_ms` of its frame other programs'.
fn heldUp(tick_ms: f64, others_ms: f64) report.Facts {
    return .{
        .budget_ms = 16.6,
        .frames = 60,
        .tick_ms = tick_ms,
        .gpu_ms = 5,
        .others_ms = others_ms,
        .systems = &.{ .{ .system = .physics, .ms = 12 }, .{ .system = .animation, .ms = 3 } },
    };
}

test "frame report: a game that only other programs slow down is not told to change" {
    try expectStart(
        \\Slowed down by other programs: a frame takes 45.0 ms on the CPU, and 60 pictures a second leave 16.6 ms.
        \\Other programs had the processor for 38.0 ms of a frame while the game was ready to go on: its own part is 7.0 ms.
        \\Next: Nothing in the game: close what else is working on this computer, or ask for a run (`frames` 300), which leaves their time out.
        \\
    , &heldUp(45, 38));
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Too slow by itself: what is dear in the game comes first.
    const both = try report.judge(arena, &heldUp(45, 20));
    try testing.expectEqualSlices(report.Kind, &.{ .physics, .other_programs }, &.{ both.findings[0].kind, both.findings[1].kind });
    try testing.expectStringStartsWith(both.verdict, "Too slow: a frame takes 45.0 ms on the CPU");
    // Fast enough with all of it, and next to nothing of it.
    const fast = try report.judge(arena, &heldUp(15, 4));
    try testing.expectEqualSlices(report.Kind, &.{ .physics, .other_programs }, &.{ fast.findings[0].kind, fast.findings[1].kind });
    try testing.expect(!fast.slow());
    const quiet = try report.judge(arena, &heldUp(15, 0.4));
    try testing.expectEqual(0, quiet.others_ms);
    for (quiet.findings) |*finding| try testing.expect(finding.kind != .other_programs);
}

test "frame report: a run leaves out what other programs took, and says how much that was" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var facts = heldUp(20, 23.1);
    facts.stretch = .{ .first = 240, .last = 299, .of = 300 };
    const found = try report.judge(arena, &facts);
    try testing.expectStringStartsWith(found.verdict, "Too slow: a frame takes 20.0 ms on the CPU");
    for (found.findings) |*finding| try testing.expect(finding.kind != .other_programs);
    try testing.expect(std.mem.indexOf(u8, try textOf(arena, &facts),
        \\Measured over frames 240 to 299 of 300, the slowest second.
        \\Other programs had the processor for 23.1 ms of each frame meanwhile. None of these times has that in it.
    ) != null);
    var text: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &text.writer };
    try out.beginObject();
    try report.writeJson(&out, arena, &found, .{ .findings = 0 });
    try out.endObject();
    try testing.expect(std.mem.indexOf(u8, text.written(), "\"gpu_ms\":5,\"other_programs_ms\":23.1,\"measured_frames\":[240,299]") != null);
}

test "frame report: a slow game's stutter comes after what it is slow with, and after its memory" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var facts = stuttering(&.{level_hitch});
    facts.tick_ms = 30;
    facts.systems = &.{ .{ .system = .physics, .ms = 20 }, .{ .system = .animation, .ms = 9 } };
    const slow = try report.judge(arena, &facts);
    try testing.expectEqualSlices(report.Kind, &.{ .physics, .hitch, .animation }, &.{ slow.findings[0].kind, slow.findings[1].kind, slow.findings[2].kind });
    facts.memory_bytes = 3 << 30;
    facts.memory_budget_bytes = 2 << 30;
    facts.held = &.{sky};
    const both = try report.judge(arena, &facts);
    try testing.expectEqualSlices(report.Kind, &.{ .physics, .texture, .hitch }, &.{ both.findings[0].kind, both.findings[1].kind, both.findings[2].kind });
}

test "frame report: a slow script is named first, with its line and the next step" {
    try expectStart(
        \\Too slow: a frame takes 21.0 ms on the CPU, and 60 pictures a second leave 16.6 ms.
        \\The script scripts/slow.lua on Tower takes 19.8 ms a frame. 92% of it is on line 12.
        \\Next: Open scripts/slow.lua:12 and do less there every frame: keep an answer that does not change, or do a part of the work each frame.
        \\
    , &.{
        .budget_ms = 16.6,
        .frames = 120,
        .tick_ms = 20.2,
        .draw_ms = 0.8,
        .gpu_ms = 2.3,
        .scripts = &.{
            .{ .path = "scripts/spin.lua", .ms = 0.1, .who = .{ .entity = 7, .name = "Coin", .copies = 40 }, .dearest_ms = 0.01 },
            .{ .path = "scripts/slow.lua", .ms = 19.8, .who = .{ .entity = 3, .name = "Tower" }, .line = .{ .path = "scripts/slow.lua", .line = 12, .share = 0.92 } },
        },
        .systems = &.{
            .{ .system = .scripts, .ms = 19.9 },
            .{ .system = .physics, .ms = 0.3, .count = 12, .named = &.{.{ .name = "Crate", .copies = 8 }} },
        },
        .passes = &.{.{ .name = "main", .ms = 2.0 }},
    });
}

test "frame report: a lamp whose shadow costs the frame is named first" {
    try expectStart(
        \\Too slow: a frame takes 24.1 ms on the GPU, and 60 pictures a second leave 16.6 ms.
        \\The light Street 12 takes 18.4 ms of the GPU a frame: its shadow is drawn again every frame, 6 pictures with 240,000 triangles in all.
        \\Next: Turn `cast_shadows` off on Street 12's Light, or make it a spot light: one picture, not six.
        \\
    , &.{
        .budget_ms = 16.6,
        .tick_ms = 5,
        .gpu_ms = 24.1,
        .scripts = &.{.{ .path = "scripts/spin.lua", .ms = 5 }},
        .lights = &.{
            .{ .who = .{ .entity = 1, .name = "Sun" }, .kind = .sun, .ms = 1.1, .shadow_pictures = 1, .shadow_triangles = 40_000 },
            .{ .who = .{ .entity = 12, .name = "Street 12" }, .kind = .point, .ms = 18.4, .shadow_pictures = 6, .shadow_triangles = 240_000 },
        },
        .drawn = &.{.{ .who = .{ .entity = 5, .name = "House", .copies = 30 }, .mesh = "assets/house.glb", .triangles = 40_000, .ms = 3.2, .how = .share }},
        .passes = &.{ .{ .name = "point_shadow", .ms = 18.4, .count = 6 }, .{ .name = "main", .ms = 4.1 }, .{ .name = "sun_shadow", .ms = 1.1 } },
    });
}

test "frame report: a texture that holds the frame up is named first, not the floor that wears it" {
    try expectStart(
        \\Too slow: a frame takes 20.5 ms on the GPU, and 60 pictures a second leave 16.6 ms.
        \\The texture assets/noise.png on Floor takes 14.9 ms of the GPU a frame: 8192 x 8192 pixels, read without mipmaps.
        \\Next: Set `mipmaps` to true in assets/noise.png.import.json, or make the picture smaller.
        \\
    , &.{
        .budget_ms = 16.6,
        .tick_ms = 0.4,
        .gpu_ms = 20.5,
        .drawn = &.{.{ .who = .{ .entity = 2, .name = "Floor" }, .mesh = "plane", .triangles = 2, .ms = 16, .how = .without, .material_ms = 15.2, .texture_ms = 14.9, .texture = "assets/noise.png" }},
        .textures = &.{.{ .path = "assets/noise.png", .who = .{ .entity = 2, .name = "Floor" }, .width = 8192, .height = 8192, .bytes = 268_435_456, .mipmaps = false }},
    });
}

test "frame report: too much memory names who holds it, as the memory's own report does" {
    try expectStart(
        \\Too much memory: the game holds 2412 MB, and the project's budget is 256 MB.
        \\The texture assets/sky.png on Dome takes 1024 MB of the graphics card's memory.
        \\Next: Make assets/sky.png 4096 x 4096.
        \\
    , &.{
        .budget_ms = 16.6,
        .tick_ms = 2,
        .gpu_ms = 3,
        .memory_bytes = 2412 << 20,
        .memory_budget_bytes = 256 << 20,
        .held = &.{sky},
        .scripts = &.{.{ .path = "scripts/spin.lua", .ms = 1 }},
        // The largest there is in view, and not what holds the memory.
        .textures = &.{.{ .path = "assets/roof.png", .width = 1024, .height = 1024, .bytes = 5 << 20 }},
    });
}

/// Nothing the report says is about `name`.
fn expectSilent(found: *const report.Report, name: []const u8) !void {
    for (found.findings) |*finding| for ([_][]const u8{ finding.name, finding.what, finding.next }) |said| {
        if (std.mem.indexOf(u8, said, name) == null) continue;
        std.debug.print("{t} {s}: {s} -> {s}\n", .{ finding.kind, finding.name, finding.what, finding.next });
        return error.NamedAllTheSame;
    };
}

test "frame report: over the memory budget, a texture that is small is not blamed for it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var usage: perf.MemoryUsage = .{};
    usage.set(.gpu_textures, 21_848);
    usage.set(.ecs, 9 << 20);
    usage.set(.lua, 590 << 20);
    const found = try report.judge(arena_state.allocator(), &.{
        .budget_ms = 16.6,
        .tick_ms = 2,
        .gpu_ms = 3,
        .memory_bytes = usage.total(),
        .memory_budget_bytes = 512 << 20,
        .memory = usage,
        .textures = &.{.{ .path = "assets/dot.png", .width = 64, .height = 64, .bytes = 21_848, .drawn_px = 10, .who = .{ .entity = 3, .name = "Dot" } }},
    });
    const first = found.culprit().?;
    try testing.expectEqual(report.Kind.memory, first.kind);
    try testing.expectEqual(590 << 20, first.bytes);
    try testing.expectEqualStrings("The most of it is what the scripts keep: 590 MB.", first.what);
    try testing.expect(std.mem.indexOf(u8, first.next, "`zigame perf --memory`") != null);
    try expectSilent(&found, "dot.png");
}

test "frame report: a game with room to spare says so and asks for nothing" {
    try expectStart(
        \\Fast enough: a frame takes 0.90 ms on the CPU and 3.1 ms on the GPU, and 60 pictures a second leave 16.6 ms.
        \\The 12 copies of Statue take 2.4 ms of the GPU a frame: 1,200,000 triangles of assets/statue.glb.
        \\Nothing has to be done.
        \\
    , &.{
        .budget_ms = 16.6,
        .tick_ms = 0.5,
        .draw_ms = 0.4,
        .draw_calls = 13,
        .gpu_ms = 3.1,
        .drawn = &.{.{ .who = .{ .entity = 4, .name = "Statue", .copies = 12 }, .mesh = "assets/statue.glb", .triangles = 1_200_000, .ms = 2.4, .how = .without }},
    });
}

test "frame report: what takes a quarter of the budget has its next step, for a computer that is not as fast" {
    try expectStart(
        \\Fast enough: a frame takes 1.3 ms on the CPU and 13.4 ms on the GPU, and 60 pictures a second leave 16.6 ms.
        \\The light Street 12 takes 10.2 ms of the GPU a frame: its shadow is drawn again every frame, 6 pictures with 48,000,012 triangles in all, the most of Statue.
        \\Nothing has to be done here. For a slower computer: Turn `cast_shadows` off on Street 12's Light, or make it a spot light: one picture, not six.
        \\
    , &.{
        .budget_ms = 16.6,
        .tick_ms = 0.1,
        .draw_ms = 1.2,
        .draw_calls = 2,
        .gpu_ms = 13.4,
        .lights = &.{.{ .who = .{ .entity = 12, .name = "Street 12" }, .kind = .point, .ms = 10.2, .how = .without, .shadow_ms = 10, .shadow_pictures = 6, .shadow_triangles = 48_000_012, .caster = .{ .name = "Statue" } }},
    });
}

test "frame report: the side that sets the frame rate leads, however dear a script is" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try report.judge(arena_state.allocator(), &.{
        .budget_ms = 16.6,
        .tick_ms = 14,
        .gpu_ms = 30,
        .scripts = &.{.{ .path = "scripts/busy.lua", .ms = 14 }},
        .passes = &.{ .{ .name = "ssao", .ms = 6 }, .{ .name = "ssao_apply", .ms = 3 }, .{ .name = "bloom_down0", .ms = 4 } },
        .post_process = .{ .entity = 1, .name = "Camera" },
    });
    try testing.expectEqual(report.Kind.effect, found.findings[0].kind);
    try testing.expectEqualStrings("ssao", found.findings[0].name);
    try testing.expectEqualStrings("Ambient occlusion takes 9.0 ms of the GPU a frame (`ssao` on Camera's PostProcess).", found.findings[0].what);
    try testing.expectEqualStrings("Lower `ssao_radius`, or set `ssao` to 0 on the PostProcess of Camera.", found.findings[0].next);
    try testing.expectEqualStrings("bloom", found.findings[1].name);
    try testing.expectEqual(report.Kind.script, found.findings[2].kind);
}

test "frame report: the rays of light that bounces are one cost, under the setting that asked for them" {
    const passes = [_]report.Pass{ .{ .name = "main", .ms = 3 }, .{ .name = "probe_rays", .ms = 9 }, .{ .name = "probe_blend", .ms = 2 }, .{ .name = "trace_tiles", .ms = 1 }, .{ .name = "probe_prefilter", .ms = 0.5 } };
    try expectFirst(
        .effect,
        "Light that bounces takes 12.0 ms of the GPU a frame (`bounced_light` on Weather's Environment).",
        "While the light changes, `medium` follows twice as many rays as `low` and `high` four times: set `bounced_light` to `low` or `off` on the Environment of Weather.",
        &.{ .budget_ms = 16.6, .gpu_ms = 17, .passes = &passes, .environment = .{ .entity = 4, .name = "Weather" } },
    );
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings("the light that bounces (`bounced_light`)", try words.passName(arena_state.allocator(), "probe_rays"));
}

test "frame report: a cost that is a share of a bigger time says about, and a timed one does not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try report.judge(arena_state.allocator(), &.{
        .budget_ms = 16.6,
        .gpu_ms = 8,
        .drawn = &.{.{ .who = .{ .name = "House" }, .mesh = "cube", .triangles = 12, .ms = 5, .how = .share }},
        .passes = &.{.{ .name = "main", .ms = 6 }},
    });
    try testing.expectEqualStrings("House takes about 5.0 ms of the GPU a frame: 12 triangles of cube.", found.findings[0].what);
    try testing.expectEqual(report.How.share, found.passes[0].rows[0].how);
}

test "frame report: the tables follow the words, with who is behind each system and pass" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const text = try textOf(arena_state.allocator(), &.{
        .budget_ms = 16.6,
        .frames = 120,
        .worst_ms = 9.4,
        .tick_ms = 5,
        .draw_ms = 1.5,
        .draw_calls = 1204,
        .gpu_ms = 3.5,
        .width = 100,
        .height = 100,
        .memory_bytes = 64 * 1024 * 1024,
        .systems = &.{
            .{ .system = .scripts, .ms = 1.0 },
            .{ .system = .physics, .ms = 4.0, .count = 1200, .named = &.{ .{ .name = "Crate", .copies = 1000 }, .{ .name = "Barrel", .copies = 200 } } },
        },
        .scripts = &.{.{ .path = "scripts/spin.lua", .ms = 1.0, .who = .{ .name = "Coin", .copies = 40 }, .dearest_ms = 0.05 }},
        .lights = &.{.{ .who = .{ .name = "Lamp", .copies = 2 }, .kind = .point, .ms = 1.5, .shadow_pictures = 12, .shadow_triangles = 24_000 }},
        .drawn = &.{.{ .who = .{ .name = "Crate", .copies = 1000 }, .mesh = "cube", .material = "wood", .triangles = 12_000, .ms = 1.2, .how = .share }},
        .passes = &.{ .{ .name = "main", .ms = 2.0, .fragments = 25_000 }, .{ .name = "point_shadow", .ms = 1.5, .count = 12 } },
    });
    const tables = text[std.mem.find(u8, text, "\nCPU").? + 1 ..];
    try testing.expectEqualStrings(
        \\CPU 6.5 ms a frame (mean of 120 frames, the slowest 9.4 ms)
        \\     4.0  physics  1,200 bodies awake
        \\                Crate   1,000 bodies awake
        \\                Barrel  200 bodies awake
        \\     1.5  drawing  1,204 draws
        \\     1.0  scripts
        \\           1.0  scripts/spin.lua  40 entities, Coin 0.05 ms
        \\
        \\GPU 3.5 ms a frame (100 x 100)
        \\     2.0  main          2.5 x the picture
        \\          ~1.2  Crate x 1,000  12,000 triangles of cube in wood
        \\     1.5  point_shadow  12 times
        \\           1.5  Lamp x 2  point, 12 shadow pictures, 24,000 triangles
        \\
        \\Memory 64 MB for textures, models, sounds, scripts and entities; `--memory` counts the rest too
        \\
    , tables);
}

test "frame report: the JSON starts with why and next, then the numbers" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const found = try report.judge(arena, &.{
        .budget_ms = 16.6,
        .tick_ms = 20,
        .gpu_ms = 1.234,
        .scripts = &.{.{ .path = "scripts/slow.lua", .ms = 19.876, .who = .{ .entity = 3, .name = "Tower" } }},
        .systems = &.{.{ .system = .scripts, .ms = 19.876 }},
    });
    var text: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &text.writer };
    try out.beginObject();
    try report.writeJson(&out, arena, &found, .{});
    try out.endObject();
    try testing.expectEqualStrings(
        \\{"why":"Too slow: a frame takes 20.0 ms on the CPU, and 60 pictures a second leave 16.6 ms. The script scripts/slow.lua on Tower takes 19.9 ms a frame.","next":"Do less in scripts/slow.lua every frame. To learn which line takes the time, ask again as it plays or run `zigame perf`.","over_budget":true,"budget_ms":16.6,"frame_ms":20,"cpu_ms":20,"gpu_ms":1.23,"findings":[{"kind":"script","side":"cpu","ms":19.88,"entity":3,"name":"scripts/slow.lua","what":"The script scripts/slow.lua on Tower takes 19.9 ms a frame.","next":"Do less in scripts/slow.lua every frame. To learn which line takes the time, ask again as it plays or run `zigame perf`."}]}
    , text.written());

    var whole: std.Io.Writer.Allocating = .init(arena);
    out = .{ .writer = &whole.writer };
    try out.beginObject();
    try report.writeJson(&out, arena, &found, .{ .findings = 0, .tables = true });
    try out.endObject();
    try testing.expect(std.mem.endsWith(u8, whole.written(),
        \\"findings":[],"tables":{"slowest_frame_ms":0,"frames":0,"cpu":[{"name":"scripts","ms":19.88,"rows":[{"name":"scripts/slow.lua","ms":19.88,"note":"Tower"}]}],"gpu":[]}}
    ));
}

test "frame report: nothing measured is said, not guessed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try report.judge(arena_state.allocator(), &.{ .budget_ms = 33.3 });
    try testing.expectEqual(0, found.findings.len);
    try testing.expectEqualStrings(words.measure_first, found.next());
    try testing.expectEqualStrings("Nothing was measured yet.", found.verdict);
}

test "frame report: copies share the part of their name without the number" {
    try testing.expectEqualStrings("Lamp", report.stemOf("Lamp 12"));
    try testing.expectEqualStrings("crate", report.stemOf("crate_03"));
    try testing.expectEqualStrings("Tree", report.stemOf("Tree (4)"));
    try testing.expectEqualStrings("Player", report.stemOf("Player"));
    try testing.expectEqualStrings("404", report.stemOf("404"));
}

test "frame report: what the other side spends comes before the culprit's own crumbs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try report.judge(arena_state.allocator(), &.{
        .budget_ms = 16.6,
        .frames = 60,
        .tick_ms = 4.6,
        .draw_ms = 14.5,
        .gpu_ms = 12.4,
        .draw_calls = 3,
        .drawn = &.{.{ .who = .{ .entity = 9, .name = "Statue", .copies = 60 }, .mesh = "assets/statue.glb", .ms = 0 }},
        .scripts = &.{.{ .path = "scripts/swing.lua", .ms = 0.46, .who = .{ .entity = 3, .name = "Street 12" }, .dearest_ms = 0.46 }},
        .systems = &.{ .{ .system = .physics, .ms = 1.2 }, .{ .system = .audio, .ms = 0.05 } },
        .lights = &.{.{ .who = .{ .entity = 3, .name = "Street 12" }, .kind = .point, .ms = 11.9, .shadow_pictures = 6, .shadow_triangles = 40_000 }},
    });
    var order: [8]report.Kind = undefined;
    for (found.findings, order[0..found.findings.len]) |*finding, *kind| kind.* = finding.kind;
    try testing.expectEqualSlices(report.Kind, &.{ .draw_calls, .light, .physics, .script }, order[0..found.findings.len]);
    // Its shadows are pictures too, of things that need not be in this one.
    // Three draws are not 14.5 ms, so the statues are not what it goes to.
    try testing.expectEqualStrings("Making the picture takes 14.5 ms of the CPU a frame: 3 draws and 6 pictures for shadows. Which of the models or the lights takes so long was not measured.", found.findings[0].what);
}

test "frame report: a game both slow and too big is told both" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try report.judge(arena_state.allocator(), &.{
        .budget_ms = 16.6,
        .frames = 60,
        .tick_ms = 21,
        .draw_ms = 2,
        .gpu_ms = 5,
        .memory_bytes = 3 << 30,
        .memory_budget_bytes = 2 << 30,
        .scripts = &.{.{ .path = "scripts/slow.lua", .ms = 19, .who = .{ .entity = 3, .name = "Tower" }, .dearest_ms = 19 }},
        .held = &.{sky},
    });
    try testing.expectEqualStrings("Too slow: a frame takes 23.0 ms on the CPU, and 60 pictures a second leave 16.6 ms. It also holds 3072 MB, over the project's budget of 2048 MB.", found.verdict);
    try testing.expectEqual(report.Kind.script, found.findings[0].kind);
    try testing.expectEqual(report.Side.memory, found.findings[1].side);
    try testing.expectEqualStrings("assets/sky.png", found.findings[1].name);
    try testing.expectEqual(report.Kind.draw_calls, found.findings[2].kind);
}

fn expectFirst(kind: report.Kind, what: []const u8, next: []const u8, facts: *const report.Facts) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try report.judge(arena_state.allocator(), facts);
    try testing.expectEqual(kind, found.findings[0].kind);
    try testing.expectEqualStrings(what, found.findings[0].what);
    try testing.expectEqualStrings(next, found.findings[0].next);
}

test "frame report: a light that costs more to shine than to cast its shadow says so" {
    const sun = report.Light{ .who = .{ .entity = 1, .name = "Sun" }, .kind = .sun, .ms = 21, .how = .without, .shadow_ms = 0.03, .shadow_pictures = 1, .shadow_triangles = 480 };
    try expectFirst(
        .light,
        "The light Sun takes 21.0 ms of the GPU a frame: lighting each pixel it reaches, and 0.03 ms to draw its shadow.",
        "Draw less over each other where Sun shines, or turn `cast_shadows` off on its Light: the shadow is looked up for each pixel too.",
        &.{ .budget_ms = 16.6, .gpu_ms = 24, .lights = &.{sun} },
    );
    var lamp = sun;
    lamp.who = .{ .entity = 2, .name = "Lamp" };
    lamp.kind = .point;
    lamp.shadow_pictures = 6;
    try expectFirst(
        .light,
        "The light Lamp takes 21.0 ms of the GPU a frame: lighting each pixel it reaches, and 0.03 ms to draw its shadow.",
        "Lower `range` on Lamp's Light, so it lights fewer pixels.",
        &.{ .budget_ms = 16.6, .gpu_ms = 24, .lights = &.{lamp} },
    );
}

test "frame report: a shadow that is kept is told by what was drawn of it again, and one that stands still costs nothing" {
    const lamp = report.Light{ .who = .{ .entity = 2, .name = "Lamp" }, .kind = .point, .ms = 12, .shadow_ms = 12, .shadow_pictures = 6, .shadow_kept = true };
    try expectFirst(
        .light,
        "The light Lamp takes 12.0 ms of the GPU a frame: its shadow is kept from frame to frame, and 6 pictures of it had to be drawn again in the last one, where something moved.",
        "Let Lamp stand still, or turn `cast_shadows` off on the small things that move in its light: what stands still costs nothing.",
        &.{ .budget_ms = 16.6, .gpu_ms = 24, .lights = &.{lamp} },
    );
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("point, 6 shadow pictures drawn again", try words.lightNote(arena, &lamp));
    var still = lamp;
    still.ms = 0;
    still.shadow_ms = 0;
    still.shadow_pictures = 0;
    try testing.expectEqualStrings("point, its shadow is kept and not drawn again", try words.lightNote(arena, &still));
    const found = try report.judge(arena, &.{ .budget_ms = 16.6, .gpu_ms = 4, .lights = &.{still} });
    for (found.findings) |*finding| try testing.expect(finding.kind != .light);
    // Finding the casters is a part of drawing the shadows, and nobody else's.
    try testing.expectEqual(words.Work.shadows, words.workOf(words.shadow_cull_pass));
    // And so are the blocks of a soft sun's map (`gpu/sun_blocks.zig`), which are no model's.
    try testing.expectEqual(words.Work.shadows, words.workOf(words.sun_blocks_pass));
    try testing.expect(words.hasOwnName(words.sun_blocks_pass));
    // As are the maps of the sun that hair asks.
    for (words.fur_shadow_passes) |name| try testing.expectEqual(words.Work.shadows, words.workOf(name));
}

test "frame report: many lamps' shadows in one pass are told as such, and contact shadows by their setting" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sun = report.Light{ .who = .{ .entity = 1, .name = "Sun" }, .kind = .sun, .ms = 2, .shadow_ms = 2, .shadow_pictures = 1, .shadow_kept = true };
    const lamp = report.Light{ .who = .{ .entity = 2, .name = "Lamp" }, .kind = .point, .ms = 0, .shadow_kept = true, .shadow_shared = true };
    // The sun answers for its own passes, not for the lamps'.
    const found = try report.judge(arena, &.{
        .budget_ms = 16.6,
        .gpu_ms = 24,
        .lights = &.{ sun, lamp },
        .passes = &.{ .{ .name = "sun_shadow", .ms = 2 }, .{ .name = words.lamp_shadows_pass, .ms = 11 }, .{ .name = "contact_shadows", .ms = 9 } },
        .post_process = .{ .entity = 3, .name = "Camera" },
        .environment = .{ .entity = 4, .name = "Weather" },
    });
    try testing.expectEqualStrings("Drawing the lamps' shadows takes 11.0 ms of the GPU a frame.", found.findings[0].what);
    try testing.expectEqualStrings("Set a lower `shadow_lights` on the Environment (0 can be 16 of them), or let lamps and what moves in their light stand still.", found.findings[0].next);
    try testing.expectEqualStrings("The contact shadows take 9.0 ms of the GPU a frame (`contact_shadows` on Weather's Environment).", found.findings[1].what);
    try testing.expectEqualStrings("Lower `contact_shadows`, or set it to 0 on the Environment of Weather.", found.findings[1].next);
    try testing.expectEqual(@as(?u32, 4), found.findings[1].entity);
    try testing.expectEqualStrings("point, its shadow is kept, and drawn with the other lamps' in `lamp_shadows`", try words.lightNote(arena, &lamp));
}

test "frame report: what is done to the whole picture goes by its size, and no model is looked for" {
    for ([_][]const u8{ "postprocess_composite", "postprocess_fxaa" }) |pass| {
        var buffer: [96]u8 = undefined;
        try expectFirst(
            .pass,
            try std.fmt.bufPrint(&buffer, "The pass `{s}` takes 19.0 ms of the GPU a frame.", .{pass}),
            "It goes by the size of the picture, whatever is in it: a smaller window takes less.",
            &.{ .budget_ms = 16.6, .gpu_ms = 24, .passes = &.{.{ .name = pass, .ms = 19 }} },
        );
    }
}

test "frame report: a see-through material is told to be drawn over itself less, not to be plainer" {
    const banner = report.Drawn{ .who = .{ .entity = 3, .name = "Banner", .copies = 12 }, .mesh = "plane", .triangles = 24, .ms = 20, .how = .without, .material_ms = 19, .see_through = true };
    try expectFirst(
        .material,
        "The see-through material of the 12 copies of Banner takes 19.0 ms of the GPU a frame: each is drawn over what is behind it.",
        "Draw fewer of Banner over each other, or set `alpha_mode` to cutout on its Material.",
        &.{ .budget_ms = 16.6, .gpu_ms = 24, .drawn = &.{banner} },
    );
}

test "frame report: the copies of a ModelScatter are told by its name, with what to change" {
    try expectFirst(
        .mesh,
        "The copies of Rocks take about 19.0 ms of the GPU a frame: 1,323,109 triangles.",
        "Lower `draw_distance` on the ModelScatter of Rocks, or give its model fewer triangles.",
        &.{ .budget_ms = 16.6, .gpu_ms = 24, .drawn = &.{.{ .who = .{ .entity = 3, .name = "Rocks" }, .sort = .copies, .triangles = 1_323_109, .ms = 19, .how = .share }} },
    );
}

test "frame report: copies that are drawn one by one are named, with the reason and what to do" {
    const pines = report.Apart{ .who = .{ .entity = 7, .name = "Pines", .copies = 41_200 }, .why = "their material is see-through", .next = "Give them a material that is solid." };
    const crates = report.Drawn{ .who = .{ .entity = 3, .name = "Crate", .copies = 8000 }, .mesh = "cube", .ms = 0.1 };
    var facts = report.Facts{ .budget_ms = 16.6, .draw_ms = 60, .draw_calls = 21_500, .gpu_ms = 1, .drawn = &.{crates}, .apart = &.{pines} };
    try expectFirst(
        .draw_calls,
        "Making the picture takes 60.0 ms of the CPU a frame: 21,500 draws. The 41,200 copies of Pines are drawn one by one, because their material is see-through.",
        "Give them a material that is solid.",
        &facts,
    );
    // A dozen take no time.
    facts.apart = &.{.{ .who = .{ .entity = 7, .name = "Pines", .copies = 12 }, .why = pines.why, .next = pines.next }};
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try report.judge(arena_state.allocator(), &facts);
    try testing.expectEqualStrings("Crate", found.culprit().?.name);
}

test "frame report: when nobody knows what making the picture takes long over, nobody is named for it" {
    const floor = report.Drawn{ .who = .{ .entity = 2, .name = "Floor" }, .mesh = "plane", .triangles = 2, .ms = 0.1 };
    const lamps = report.Light{ .who = .{ .entity = 5, .name = "Lamp", .copies = 12_000 }, .kind = .point, .ms = 0 };
    const facts = report.Facts{ .budget_ms = 16.6, .draw_ms = 60, .draw_calls = 1, .gpu_ms = 1, .drawn = &.{floor}, .lights = &.{lamps} };
    try expectFirst(
        .draw_calls,
        "Making the picture takes 60.0 ms of the CPU a frame: 1 draw and 12,000 lights. Which of the models or the lights takes so long was not measured.",
        "Leave a part of the scene out and ask again (`visible` off on a MeshRenderer, `intensity` 0 on a Light): what makes it quicker is what to have less of.",
        &facts,
    );
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try report.judge(arena_state.allocator(), &facts);
    try testing.expectEqual(null, found.culprit().?.entity);
    try testing.expectEqualStrings("drawing", found.culprit().?.name);
    // Eighty crates are not what sixty milliseconds go to either.
    const crates = report.Drawn{ .who = .{ .entity = 3, .name = "Crate", .copies = 80 }, .mesh = "cube", .triangles = 960, .ms = 0.1 };
    const few = try report.judge(arena_state.allocator(), &.{ .budget_ms = 16.6, .draw_ms = 60, .draw_calls = 80, .gpu_ms = 1, .drawn = &.{crates} });
    try testing.expectEqualStrings("Making the picture takes 60.0 ms of the CPU a frame: 80 draws. Which of the models or the lights takes so long was not measured.", few.culprit().?.what);
    // Eight thousand are.
    const many = try report.judge(arena_state.allocator(), &.{ .budget_ms = 16.6, .draw_ms = 60, .draw_calls = 8000, .gpu_ms = 1, .drawn = &.{.{
        .who = .{ .entity = 3, .name = "Crate", .copies = 8000 },
        .mesh = "cube",
        .ms = 0.1,
    }} });
    try testing.expectEqualStrings("Crate", many.culprit().?.name);
}

test "frame report: a screen's drawing is the screen's, and not the picture's" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try report.judge(arena_state.allocator(), &.{
        .budget_ms = 16.6,
        .tick_ms = 2,
        .draw_ms = 46,
        .draw_calls = 1,
        .gpu_ms = 1,
        .systems = &.{.{ .system = .ui, .ms = 1.5, .draw_ms = 45.6, .count = 577, .named = &.{ .{ .name = "menu", .copies = 577 }, .{ .name = words.scene_labels, .copies = 3 } } }},
        .drawn = &.{.{ .who = .{ .entity = 4, .name = "Statue" }, .mesh = "cube", .triangles = 12, .ms = 0.05 }},
    });
    const first = found.culprit().?;
    try testing.expectEqual(report.Kind.ui, first.kind);
    try testing.expectEqualStrings("menu", first.name);
    try testing.expectApproxEqAbs(47.1, first.ms, 0.001);
    try testing.expectEqualStrings("The game's screens take 47.1 ms a frame, 45.6 ms of it to draw them: 580 things on the screens, the most of menu (577).", first.what);
    try testing.expectEqualStrings("Show fewer things at once on menu: put long lists in a `List`, which has only the rows in sight, and close screens nobody sees.", first.next);
    try expectSilent(&found, "Statue");
    // The table has the time once, in the screens' row.
    for (found.systems) |*row| {
        const expected: f64 = if (std.mem.eql(u8, row.name, "ui")) 47.1 else if (std.mem.eql(u8, row.name, "drawing")) 0.4 else continue;
        try testing.expectApproxEqAbs(expected, row.ms.?, 0.001);
    }
}

test "frame report: a ground of two triangles is not told to have fewer" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try report.judge(arena_state.allocator(), &.{
        .budget_ms = 16.6,
        .tick_ms = 1,
        .gpu_ms = 40,
        .drawn = &.{
            .{ .who = .{ .entity = 1, .name = "Ground" }, .mesh = "plane", .triangles = 2, .pixels = 2_073_600, .ms = 22 },
            .{ .who = .{ .entity = 2, .name = "Statue" }, .mesh = "assets/statue.glb", .triangles = 4_000_000, .pixels = 500_000, .ms = 12 },
            .{ .who = .{ .entity = 3, .name = "Wall" }, .mesh = "assets/wall.glb", .triangles = 90_000, .pixels = 800_000, .detail_off = true, .ms = 5 },
        },
    });
    const expected = [_][]const u8{
        "It is the pixels Ground covers, not its triangles: let fewer lights reach it, or show less of it at once.",
        "Give Statue a model with fewer triangles, or hide it far away (a Lod with `cull_distance`).",
        "It is the pixels Wall covers, not its triangles: let fewer lights reach it, or show less of it at once.",
    };
    for (expected, found.findings[0..3]) |next, *finding| try testing.expectEqualStrings(next, finding.next);
}

test "frame report: a screen with six things on it is not told to show fewer" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try report.judge(arena_state.allocator(), &.{
        .budget_ms = 16.6,
        .tick_ms = 0.2,
        .draw_ms = 21,
        .gpu_ms = 1,
        .systems = &.{.{ .system = .ui, .ms = 0.2, .draw_ms = 20.3, .count = 6, .named = &.{.{ .name = "title", .copies = 6 }} }},
    });
    const first = found.culprit().?;
    // The screen was timed by itself. What on it takes long was not.
    try testing.expectEqualStrings("title", first.name);
    try testing.expectEqualStrings("The game's screens take 20.5 ms a frame, 20.3 ms of it to draw them: 6 things on the screens, all of title. Which of them takes so long was not measured.", first.what);
    try testing.expectEqualStrings("Hide a part of what is on the screens and ask again (`visible` off on a Panel, a Text or a Label): what makes it quicker is what to make simpler.", first.next);
}

test "frame report: who is one of many is not told to be what a system takes long for" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const site = [_]report.Named{
        .{ .entity = 7, .name = "Rope link", .copies = 8 }, .{ .name = "Crate", .copies = 7 }, .{ .name = "Barrel", .copies = 7 }, .{ .name = "Plank", .copies = 7 },
        .{ .name = "Ball", .copies = 6 },                   .{ .name = "Bin", .copies = 6 },   .{ .name = "Chair", .copies = 5 },  .{ .name = "Table", .copies = 5 },
        .{ .name = "Lamp", .copies = 4 },                   .{ .name = "Sign", .copies = 3 },  .{ .name = "Cart", .copies = 3 },
    };
    const found = try report.judge(arena_state.allocator(), &.{
        .budget_ms = 16.6,
        .tick_ms = 60,
        .gpu_ms = 1,
        .systems = &.{
            .{ .system = .physics, .ms = 30, .count = 61, .named = &site },
            .{ .system = .animation, .ms = 20, .count = 2, .named = &.{ .{ .entity = 1, .name = "Fox" }, .{ .entity = 2, .name = "Bear" } } },
            .{ .system = .particles, .ms = 10, .count = 90, .named = &.{ .{ .entity = 3, .name = "Smoke", .copies = 60 }, .{ .entity = 4, .name = "Fire", .copies = 30 } } },
        },
        .parts = &.{
            .{ .kind = .ground, .ms = 5, .named = &.{ .{ .entity = 5, .name = "Earth" }, .{ .entity = 6, .name = "Moon" } } },
            .{ .kind = .cloth, .ms = 4, .named = &.{ .{ .entity = 8, .name = "Flag" }, .{ .entity = 9, .name = "Sail" } } },
        },
    });
    const expected = [_]struct { report.Kind, ?u32, []const u8, []const u8, []const u8 }{
        // What there is most of is told, and it is not the advice.
        .{ .physics, null, "physics", "61 bodies awake, the most of Rope link (8).", "Let bodies come to rest, " },
        .{ .animation, null, "animation", "", "Set `playing` to false on the Animator of models that are far away" },
        .{ .particles, 3, "Smoke", "90 particles alive, the most of Smoke (60).", "Lower `rate` or `max_particles` on the ParticleEmitter of Smoke, " },
        .{ .ground, null, "making the ground", "there are 2 grounds, and which of them takes the most was not measured.", "Lower `resolution` on what makes the ground" },
        .{ .cloth, null, "the cloth", "2 Cloths, ", "Lower `cols`, `rows` or `substeps` on the Cloths, " },
    };
    for (expected) |one| {
        const kind, const entity, const name, const what, const next = one;
        const finding = for (found.findings) |*finding| {
            if (finding.kind == kind) break finding;
        } else return error.NotTold;
        errdefer std.debug.print("{s}: {s} -> {s}\n", .{ finding.name, finding.what, finding.next });
        try testing.expectEqual(entity, finding.entity);
        try testing.expectEqualStrings(name, finding.name);
        try testing.expect(std.mem.indexOf(u8, finding.what, what) != null);
        try testing.expect(std.mem.startsWith(u8, finding.next, next));
    }
}

test "frame report: each thing made for a picture says what to do about it, with a name and without" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const alone = [_]report.Named{.{ .entity = 7, .name = "Home", .copies = 12_000 }};
    const several = [_]report.Named{ .{ .entity = 7, .name = "Home" }, .{ .entity = 8, .name = "Moon" } };
    const expected = [_]struct { parts.Kind, []const u8, []const u8 }{
        .{ .drawn_particles, "Drawing the particles takes 9.0 ms of the CPU a frame: 12,000 particles, all of Home.", "`max_particles`" },
        .{ .drawn_effects, "Drawing the effects takes 9.0 ms of the CPU a frame: 12,000 effects, all of Home.", "a smaller `far`" },
        .{ .waves, "The waves of the water take 9.0 ms of the CPU a frame: 12,000 points, all of Home.", "`resolution`" },
        .{ .drawn_ground, "Drawing the ground takes 9.0 ms of the CPU a frame: there are 12,000 grounds, and which of them takes the most was not measured.", "`draw_distance`" },
        .{ .drawn_cloth, "Drawing the cloth takes 9.0 ms of the CPU a frame: 12,000 Cloths, all of Home.", "is sent again for every picture it is in." },
        .{ .poses, "Posing the models takes 9.0 ms of the CPU a frame: 12,000 models, all of Home.", "is posed again for every picture it is in." },
        .{ .sprites, "The sprites take 9.0 ms of the CPU a frame: 12,000 sprites and tiles, all of Home.", "bring the camera nearer" },
        .{ .drawn_crowds, "Drawing the crowds takes 9.0 ms of the CPU a frame: 12,000 units, all of Home.", "`capacity`" },
        .{ .decals, "The decals take 9.0 ms of the CPU a frame: 12,000 Decals, all of Home.", "Take out the Decals" },
        .{ .probes, "The reflection probes take 9.0 ms of the CPU a frame: 12,000 `realtime` ReflectionProbes, all of Home.", "Turn `realtime` off" },
        .{ .air, "The air and the full sky take 9.0 ms of the CPU a frame: 12,000 Environments, all of Home.", "Have fewer FogVolumes" },
        .{ .bounced_light, "Light that bounces takes 9.0 ms of the CPU a frame.", "`bounced_light`" },
    };
    var told: std.EnumSet(parts.Kind) = .empty;
    for (expected) |one| {
        const kind, const what, const next = one;
        told.insert(kind);
        const part = report.Part{ .kind = kind, .ms = 9, .named = &alone };
        try testing.expectEqualStrings(what, try words.partWhat(arena, &part));
        for ([_][]const report.Named{ &alone, &several, &.{} }) |named| {
            const says = try words.partNext(arena, &.{ .kind = kind, .ms = 9, .named = named });
            errdefer std.debug.print("{t}: {s}\n", .{ kind, says });
            // A name leads only when the greater part is that one's.
            try testing.expectEqual(named.len == 1, std.mem.indexOf(u8, says, "Home") != null);
            if (named.len != 0) try testing.expect(std.mem.indexOf(u8, says, next) != null);
        }
    }
    // What comes from the disk is nobody's (`frame_report_surface_tests.zig`).
    told.insert(.loading);
    for (std.enums.values(parts.Kind)) |kind| if (kind.system() == .render) try testing.expect(told.contains(kind));
}

test "frame report: effects are told by their files, each with all that play it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const passes = [_]report.Pass{ .{ .name = "effects", .ms = 11 }, .{ .name = "effects simulation", .ms = 4 }, .{ .name = "effects half", .ms = 3 }, .{ .name = "main", .ms = 3 } };
    var facts: report.Facts = .{
        .budget_ms = 16.6,
        .tick_ms = 4,
        .gpu_ms = 21,
        .systems = &.{.{ .system = .particles, .ms = 3 }},
        .parts = &.{.{ .kind = .effects, .ms = 2.5, .named = &.{ .{ .name = "hit_2", .copies = 30 }, .{ .name = "bonfire", .copies = 4 } } }},
        .effect_files = &.{ .{ .name = "hit_2", .ms = 6 }, .{ .name = "bonfire", .copies = 4, .ms = 12 } },
        .passes = &passes,
    };
    {
        const found = try report.judge(arena, &facts);
        const said = [_][2][]const u8{
            .{ "The effect bonfire takes about 12.0 ms of the GPU a frame: 4 of them are in the picture.", "Have fewer of bonfire in the picture at once, or lower `rate`, `burst` or `size` of the emitters of bonfire; `perf.effects_ms` is what all effects together may take." },
            .{ "The effect hit_2 takes about 6.0 ms of the GPU a frame.", "Lower `rate`, `burst` or `size` of the emitters of hit_2; `perf.effects_ms` is what all effects together may take." },
        };
        for (found.findings[0..said.len], said) |*finding, expected| {
            try testing.expectEqual(report.Kind.effect_file, finding.kind);
            try testing.expectEqualStrings(expected[0], finding.what);
            try testing.expectEqualStrings(expected[1], finding.next);
        }
        const worked_on = for (found.findings) |*finding| {
            if (finding.kind == .effect_file and finding.side == .cpu) break finding;
        } else return error.NotTold;
        try testing.expectEqualStrings("The effects take 2.5 ms a frame: 34 effects, the most of hit_2 (30).", worked_on.what);
        try testing.expectEqualStrings("Play fewer of hit_2 at once: each one is worked on every frame, seen or not.", worked_on.next);
        // None of their passes is told a second time by its own name, and the
        // files are under the dearest of them.
        for (found.findings) |*finding| try testing.expect(finding.kind != .pass or !std.mem.startsWith(u8, finding.name, "effects"));
        try testing.expectEqualStrings("effects", found.passes[0].name);
        try testing.expectEqual(2, found.passes[0].rows.len);
        try testing.expectEqualStrings("bonfire x 4", found.passes[0].rows[0].name);
        try testing.expectEqualStrings("hit_2", found.passes[0].rows[1].name);
        for (found.passes[1..]) |*row| try testing.expectEqual(0, row.rows.len);
    }
    // Nobody has timed the files yet: what their passes take is told once.
    facts.effect_files = &.{.{ .name = "bonfire" }};
    const found = try report.judge(arena, &facts);
    try testing.expectEqualStrings("Moving and drawing the effects takes 18.0 ms of the GPU a frame.", found.culprit().?.what);
    try testing.expectEqualStrings("Have fewer effects in the picture at once, or lower `rate`, `burst` or `size` in their files.", found.culprit().?.next);
    var told: usize = 0;
    for (found.findings) |*finding| told += @intFromBool(std.mem.indexOf(u8, finding.what, "drawing the effects") != null);
    try testing.expectEqual(1, told);
}

test "frame report: what effects throw is told as theirs, and not to grow less" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pieces = report.Named{ .name = "what effects throw" };
    const found = try report.judge(arena, &.{
        .budget_ms = 1,
        .gpu_ms = 4,
        .drawn = &.{.{ .who = pieces, .sort = .thrown, .ms = 2.4, .how = .share, .triangles = 57_600 }},
        .lights = &.{.{ .who = .{ .entity = 1, .name = "Sun" }, .kind = .sun, .ms = 1.2, .shadow_ms = 1.2, .shadow_pictures = 3, .shadow_triangles = 115_200, .caster = pieces }},
    });
    const first = found.culprit().?;
    try testing.expectEqualStrings("What effects throw takes about 2.4 ms of the GPU a frame: 57,600 triangles.", first.what);
    try testing.expectEqualStrings("Throw fewer pieces: lower `rate` or `burst` of the emitters whose `draw` is mesh, or give them a `mesh` with fewer triangles.", first.next);
    try testing.expectEqualStrings("The light Sun takes 1.2 ms of the GPU a frame: its shadow is drawn again every frame, 3 pictures with 115,200 triangles in all, the most of what effects throw.", found.findings[1].what);
}

test "frame report: effects a picture has no room for are told with what they may take" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = [_]report.EffectFile{ .{ .name = "hit_2", .ms = 1.2 }, .{ .name = "bonfire", .copies = 4, .ms = 3 } };
    const all_of_it = "The effect bonfire takes about 3.0 ms of the GPU a frame: 4 of them are in the picture.";
    const cases = [_]struct { report.EffectsHeld, []const report.EffectFile, []const u8 }{
        .{ .{}, &files, all_of_it },
        .{ .{ .budget_ms = 4.2 }, &files, all_of_it },
        .{ .{ .budget_ms = 4.2, .share = 0.4 }, &files, all_of_it ++ " Effects may take 4.2 ms, so they are drawn at 40 %." },
        .{ .{ .budget_ms = 4.2, .share = 0.4, .left_out = 1 }, &files, all_of_it ++ " Effects may take 4.2 ms, so they are drawn at 40 % and 1 is left out." },
        .{ .{ .budget_ms = 4.2, .left_out = 2 }, &files, all_of_it ++ " Effects may take 4.2 ms, so 2 are left out." },
        // None is in the picture, and so none has a name here.
        .{ .{ .budget_ms = 0.25, .share = 0, .left_out = 3 }, &.{}, "Moving and drawing the effects takes 4.2 ms of the GPU a frame. Effects may take 0.25 ms, so all 3 are left out." },
        .{ .{ .budget_ms = 0.25, .share = 0, .left_out = 1 }, &.{}, "Moving and drawing the effects takes 4.2 ms of the GPU a frame. Effects may take 0.25 ms, so 1 is left out." },
    };
    for (cases) |case| {
        const held, const drawn, const expected = case;
        const found = try report.judge(arena, &.{
            .budget_ms = 1,
            .gpu_ms = 4.2,
            .effect_files = drawn,
            .effects_held = held,
            .passes = &.{ .{ .name = "effects", .ms = 3 }, .{ .name = "effects light", .ms = 1.2 } },
        });
        try testing.expectEqualStrings(expected, found.culprit().?.what);
        // It is said once, by the dearest of them.
        if (drawn.len != 0) try testing.expectEqualStrings("The effect hit_2 takes about 1.2 ms of the GPU a frame.", found.findings[1].what);
    }
}

test "frame report: a run that found no line does not send its reader to a run" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const slow = [_]report.Script{.{ .path = "scripts/crowd.lua", .ms = 45.4, .who = .{ .entity = 3, .name = "Crowd" }, .dearest_ms = 45.4 }};
    const found = try report.judge(arena_state.allocator(), &.{ .budget_ms = 16.6, .tick_ms = 45.4, .stretch = .{ .first = 0, .last = 59, .of = 60 }, .scripts = &slow });
    try testing.expectEqualStrings("Do less in scripts/crowd.lua every frame: keep an answer that does not change, or do a part of the work each frame.", found.culprit().?.next);
}

test "frame report: a budget that has several steps of the game in a frame says so" {
    try testing.expectEqual(1, report.stepsOwed(4));
    try testing.expectEqual(1, report.stepsOwed(16.6));
    try testing.expectEqual(2, report.stepsOwed(33.3));
    try testing.expectEqual(3, report.stepsOwed(50));
    try expectStart(
        \\Too slow: a frame, which is 2 steps of the game, takes 46.4 ms on the CPU, and 30 pictures a second leave 33.3 ms.
        \\The script scripts/crowd.lua on Crowd takes 45.4 ms a frame.
        \\Next: Do less in scripts/crowd.lua every frame. To learn which line takes the time, ask again as it plays or run `zigame perf`.
        \\
    , &.{
        .budget_ms = 33.3,
        .steps_a_frame = 2,
        .tick_ms = 45.4,
        .draw_ms = 1,
        .gpu_ms = 2,
        .scripts = &.{.{ .path = "scripts/crowd.lua", .ms = 45.4, .who = .{ .entity = 3, .name = "Crowd" }, .dearest_ms = 45.4 }},
    });
}

test "frame report: how each pixel moves is told as of the effect that asked for it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const main: report.Pass = .{ .name = "main", .ms = 6 };
    const velocity: report.Pass = .{ .name = "velocity", .ms = 14 };
    const taa: report.Pass = .{ .name = "taa", .ms = 2 };
    const blur: report.Pass = .{ .name = "motion_blur", .ms = 3 };
    const camera: report.Named = .{ .entity = 1, .name = "Camera" };
    {
        const found = try report.judge(arena, &.{ .budget_ms = 16.6, .gpu_ms = 22, .passes = &.{ main, velocity, taa }, .post_process = camera });
        const first = found.culprit().?;
        try testing.expectEqualStrings("taa", first.name);
        try testing.expectEqualStrings("Temporal antialiasing takes 16.0 ms of the GPU a frame (`taa` on Camera's PostProcess).", first.what);
        try testing.expectEqualStrings("Turn `taa` off, or use `fxaa` on the PostProcess of Camera.", first.next);
        try expectSilent(&found, "otion blur");
        try expectSilent(&found, "motion_blur");
    }
    {
        const found = try report.judge(arena, &.{ .budget_ms = 16.6, .gpu_ms = 23, .passes = &.{ main, velocity, blur }, .post_process = camera });
        try testing.expectEqualStrings("motion_blur", found.culprit().?.name);
        try testing.expectApproxEqAbs(17, found.culprit().?.ms, 0.001);
        try expectSilent(&found, "taa");
    }
    // Both of them do: turning one off would not take it away.
    const found = try report.judge(arena, &.{ .budget_ms = 16.6, .gpu_ms = 25, .passes = &.{ main, velocity, taa, blur }, .post_process = camera });
    const first = found.culprit().?;
    try testing.expectEqual(report.Kind.pass, first.kind);
    try testing.expectEqualStrings("Finding out how each pixel moves takes 14.0 ms of the GPU a frame.", first.what);
    try testing.expectEqualStrings("Both `taa` and `motion_blur` need it: it is gone when both are off.", first.next);
}

test "frame report: what rebuilds a picture is told by the setting that asked for it, and so is what it shares" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const camera: report.Named = .{ .entity = 1, .name = "Camera" };
    const main: report.Pass = .{ .name = "main", .ms = 6 };
    const rebuilt = [_]report.Pass{
        .{ .name = "velocity", .ms = 4 },
        .{ .name = "crowd_motion", .ms = 1 },
        .{ .name = "layer_surfaces", .ms = 0.5 },
        .{ .name = "layer_change", .ms = 1.5 },
        .{ .name = "temporal_follow", .ms = 2 },
        .{ .name = "temporal_gather", .ms = 5 },
        .{ .name = "temporal_sharpen", .ms = 1 },
    };
    {
        const found = try report.judge(arena, &.{ .budget_ms = 16.6, .gpu_ms = 21, .passes = &([_]report.Pass{main} ++ rebuilt), .post_process = camera });
        const first = found.culprit().?;
        try testing.expectEqualStrings("resolution", first.name);
        try testing.expectEqual(null, first.entity);
        try testing.expectApproxEqAbs(15, first.ms, 0.001);
        try testing.expectEqualStrings("Rebuilding the picture from the frames before it takes 15.0 ms of the GPU a frame (`resolution` in the project's `rendering`).", first.what);
        try testing.expectEqualStrings("Set `upscaler` to `spatial` in the project's `rendering.resolution`: each frame is enlarged alone, which is quicker and less sharp.", first.next);
        for ([_][]const u8{ "`taa`", "motion_blur", "Camera" }) |other| try expectSilent(&found, other);
    }
    {
        // Motion blur needs to know what moved too, and not what changed.
        const blur: report.Pass = .{ .name = "motion_blur", .ms = 2 };
        const found = try report.judge(arena, &.{ .budget_ms = 16.6, .gpu_ms = 23, .passes = &([_]report.Pass{ main, blur } ++ rebuilt), .post_process = camera });
        try testing.expectApproxEqAbs(10, found.culprit().?.ms, 0.001);
        for (found.findings) |*finding| {
            if (!std.mem.eql(u8, finding.name, "velocity")) continue;
            try testing.expectEqualStrings("Finding out how each pixel moves takes 4.0 ms of the GPU a frame.", finding.what);
            try testing.expectEqualStrings("Both `resolution` and `motion_blur` need it: it is gone when both are off.", finding.next);
            break;
        } else return error.NobodySaidIt;
    }
    try expectFirst(
        .effect,
        "Making the picture as large as the window takes 11.0 ms of the GPU a frame (`resolution` in the project's `rendering`).",
        "It goes by the size of the window, whatever is in the picture.",
        &.{ .budget_ms = 16.6, .gpu_ms = 17, .passes = &.{ main, .{ .name = "upscale", .ms = 11 } }, .post_process = camera },
    );
}

test "frame report: of a scene drawn at half the size, each pass is held against what it is drawn into" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const facts: report.Facts = .{
        .budget_ms = 16.6,
        .frames = 60,
        .tick_ms = 1,
        .gpu_ms = 3.5,
        .width = 100,
        .height = 100,
        .scene = .{ .across = 0.5, .down = 0.5 },
        .passes = &.{ .{ .name = "main", .ms = 2, .fragments = 5000 }, .{ .name = "temporal_gather", .ms = 1, .fragments = 10_000 }, .{ .name = "motion_blur", .ms = 0.5, .fragments = 10_000 } },
    };
    const text = try textOf(arena, &facts);
    try testing.expectEqualStrings(
        \\GPU 3.5 ms a frame (100 x 100, the scene at 50 x 50)
        \\     2.0  main             2.0 x the scene's size
        \\     1.0  temporal_gather  1.0 x the picture
        \\    0.50  motion_blur      1.0 x the picture
        \\
    , text[std.mem.find(u8, text, "\nGPU").? + 1 ..]);
    try testing.expect(std.mem.find(u8, text, "it shades the picture 2.0 times over") != null);

    var json: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &json.writer };
    try out.beginObject();
    try report.writeJson(&out, arena, &try report.judge(arena, &facts), .{ .findings = 0, .tables = true });
    try out.endObject();
    try testing.expect(std.mem.find(u8, json.written(), "\"picture\":[100,100],\"scene\":[50,50]") != null);
}

test "frame report: what the scripts take and no file has is told, and not left out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const quick = report.Script{ .path = "scripts/coin.lua", .ms = 0.2, .who = .{ .entity = 1, .name = "Coin" }, .dearest_ms = 0.2 };
    {
        const found = try report.judge(arena, &.{
            .budget_ms = 16.6,
            .tick_ms = 14,
            .gpu_ms = 1,
            .systems = &.{.{ .system = .scripts, .ms = 13.8 }},
            .scripts = &.{quick},
            .other_scripts = .{ .files = 299, .ms = 13.6, .most_ms = 0.2 },
        });
        try testing.expectEqualStrings("299 script files more take 13.6 ms a frame together, and none of them more than 0.20 ms.", found.culprit().?.what);
        const rows = found.systems[0].rows;
        try testing.expectEqual(2, rows.len);
        try testing.expectEqualStrings("299 more files", rows[1].name);
        try testing.expectApproxEqAbs(13.6, rows[1].ms.?, 0.001);
    }
    // The clock saw more than any file has.
    const found = try report.judge(arena, &.{ .budget_ms = 16.6, .tick_ms = 14, .gpu_ms = 1, .systems = &.{.{ .system = .scripts, .ms = 13.8 }}, .scripts = &.{quick} });
    try testing.expectEqualStrings("Of the 13.8 ms the scripts take a frame, 13.6 ms is in no file's own calls: what it is was not measured.", found.culprit().?.what);
    try testing.expectEqualStrings(words.unfiled_row, found.systems[0].rows[1].name);
    // A hair's difference is the clock's own reading.
    const exact = try report.judge(arena, &.{ .budget_ms = 16.6, .tick_ms = 1, .gpu_ms = 1, .systems = &.{.{ .system = .scripts, .ms = 0.21 }}, .scripts = &.{quick} });
    try testing.expectEqual(1, exact.systems[0].rows.len);
    for (exact.findings) |*finding| try testing.expect(std.mem.indexOf(u8, finding.what, "no file's") == null);
}

test "frame report: of the built-in behaviours it says who has one, and that nobody timed each" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try report.judge(arena_state.allocator(), &.{
        .budget_ms = 16.6,
        .tick_ms = 34,
        .gpu_ms = 1,
        .systems = &.{.{ .system = .behaviours, .ms = 33, .count = 415, .named = &.{ .{ .name = "Mover", .copies = 412 }, .{ .name = "Tween", .copies = 3 } } }},
        .parts = &.{
            .{ .kind = .native, .name = "pathfinding", .ms = 21 },
            .{ .kind = .fights, .ms = 5, .named = &.{.{ .entity = 7, .name = "Ring", .copies = 1 }} },
        },
    });
    const kinds = [_]report.Kind{ .native, .behaviours, .fight };
    const said = [_][]const u8{
        "The native system pathfinding takes 21.0 ms a frame.",
        "The built-in behaviours take 7.0 ms a frame: 412 entities with a Mover and 3 with a Tween. Which of them takes the most was not measured.",
        "The fights take 5.0 ms a frame: 1 FightStage, all of Ring.",
    };
    for (found.findings[0..3], kinds, said) |*finding, kind, expected| {
        try testing.expectEqual(kind, finding.kind);
        try testing.expectEqualStrings(expected, finding.what);
    }
    // Never "fewer Movers": it may be the three Tweens.
    try testing.expectEqualStrings("behaviours", found.findings[1].name);
    try testing.expectEqualStrings("Remove the entities that are done or far away: each one with a behaviour is worked on every frame.", found.findings[1].next);
    const rows = found.systems[0].rows;
    try testing.expectEqualStrings("native system pathfinding", rows[0].name);
    try testing.expectEqualStrings("fights", rows[1].name);
    try testing.expectEqualStrings("1 FightStage", rows[1].note);
}

test "frame report: the ground, a crowd and what is nobody's are told by their names" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try report.judge(arena_state.allocator(), &.{
        .budget_ms = 16.6,
        .gpu_ms = 31,
        .passes = &.{.{ .name = "main", .ms = 30 }},
        .drawn = &.{
            .{ .who = .{ .entity = 1, .name = "Homeworld" }, .sort = .planet, .triangles = 90_000, .ms = 12, .how = .share },
            .{ .who = .{ .entity = 2, .name = "Swarm" }, .sort = .crowd, .triangles = 60_000, .ms = 8, .how = .share },
            .{ .who = .{ .entity = 3, .name = "Flag", .copies = 40 }, .sort = .cloth, .triangles = 20_000, .ms = 3, .how = .share },
            .{ .who = .{ .entity = 4, .name = "Crate", .copies = 8 }, .mesh = "cube", .triangles = 96, .ms = 0.1, .how = .share },
        },
        .undrawn_ms = 6,
    });
    const said = [_][]const u8{
        "The ground of Homeworld takes about 12.0 ms of the GPU a frame: 90,000 triangles.",
        "The crowd Swarm takes about 8.0 ms of the GPU a frame: 60,000 triangles.",
        "Drawing the scene takes about 6.0 ms of the GPU a frame beside everything named here: what it is was not measured.",
        "The 40 Cloths of Flag take about 3.0 ms of the GPU a frame: 20,000 triangles.",
    };
    for (found.findings[0..said.len], said) |*finding, expected| try testing.expectEqualStrings(expected, finding.what);
    try testing.expectEqualStrings("Lower `lod_distance` or `resolution` on Homeworld: less of its ground is drawn in full detail.", found.findings[0].next);
    try testing.expectEqual(report.Kind.crowd, found.findings[1].kind);
    const rows = found.passes[0].rows;
    try testing.expectEqualStrings("90,000 triangles of ground", rows[0].note);
    try testing.expectEqualStrings(words.undrawn_row, rows[2].name);
}

test "frame report: the clouds are told by their entity, or by nobody's while the weather brings them, with a step to take" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const passes = [_]report.Pass{ .{ .name = "main", .ms = 2 }, .{ .name = "cloud_march", .ms = 11 }, .{ .name = "cloud_noise", .ms = 1 } };
    var facts = report.Facts{ .budget_ms = 16.6, .gpu_ms = 18, .passes = &passes, .environment = .{ .entity = 4, .name = "Weather" }, .clouds = .{ .entity = 7, .name = "Sky" } };
    const own = (try report.judge(arena, &facts)).culprit().?;
    try testing.expectEqual(report.Kind.effect, own.kind);
    try testing.expectEqual(@as(?u32, 7), own.entity);
    try testing.expectEqualStrings("The clouds in the sky take 12.0 ms of the GPU a frame (`coverage` on Sky's Clouds).", own.what);
    try testing.expectEqualStrings("Lower `cloud_quality` in the project's rendering settings (`medium` takes about half of what `high` does), or set `coverage` and `high_clouds` to 0 on the Clouds of Sky.", own.next);
    facts.clouds = .{};
    const brought = (try report.judge(arena, &facts)).culprit().?;
    try testing.expectEqualStrings("The clouds in the sky take 12.0 ms of the GPU a frame (`coverage`).", brought.what);
    try testing.expect(@hasField(@import("../project/rendering_settings.zig").Settings, "cloud_quality"));
    const components = @import("../components/mod.zig");
    try testing.expect(@hasField(components.Clouds, "coverage") and @hasField(components.Clouds, "high_clouds"));
    try testing.expectEqualStrings("the clouds (`Clouds`)", try words.passName(arena, "cloud_march"));
    try testing.expectEqualStrings("the shapes of the clouds, made once (`Clouds`)", try words.passName(arena, "cloud_noise"));
}

test "frame report: rain is told by its Weather, all of its passes together, with a step to take" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const passes = [_]report.Pass{ .{ .name = "main", .ms = 2 }, .{ .name = "rain_map", .ms = 1 }, .{ .name = "rain_drops", .ms = 4 }, .{ .name = "rain", .ms = 9 } };
    const facts = report.Facts{ .budget_ms = 16.6, .gpu_ms = 18, .passes = &passes, .weather = .{ .entity = 7, .name = "Sky" } };
    const falls = (try report.judge(arena, &facts)).culprit().?;
    try testing.expectEqual(report.Kind.effect, falls.kind);
    try testing.expectEqual(@as(?u32, 7), falls.entity);
    try testing.expectEqualStrings("What falls out of the sky takes 14.0 ms of the GPU a frame (`kind` on Sky's Weather).", falls.what);
    try testing.expectEqualStrings("Lower `weather_quality` in the project's rendering settings (each step has half as many drops), or lower `intensity` on the Weather of Sky.", falls.next);
    try testing.expect(@hasField(@import("../project/rendering_settings.zig").Settings, "weather_quality"));
    const components = @import("../components/mod.zig");
    try testing.expect(@hasField(components.Weather, "kind") and @hasField(components.Weather, "intensity"));
    // Laid over a whole picture it goes by the window, in the scene by the scene.
    try testing.expect(words.goesByWindow("rain_whole", &passes) and !words.goesByWindow("rain", &passes));
    for ([_][]const u8{ "rain", "rain_whole", "rain_drops", "rain_map" }) |pass| try testing.expect(std.mem.indexOf(u8, try words.passName(arena, pass), "`Weather`") != null);
}

test "frame report: the air and the full sky are told by their settings, with a step to take" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const passes = [_]report.Pass{ .{ .name = "main", .ms = 2 }, .{ .name = "air_light", .ms = 9 }, .{ .name = "air_sum", .ms = 3 }, .{ .name = "sky_tables", .ms = 4 } };
    const found = try report.judge(arena, &.{ .budget_ms = 16.6, .gpu_ms = 18, .passes = &passes, .environment = .{ .entity = 4, .name = "Weather" } });
    const air = found.culprit().?;
    try testing.expectEqual(report.Kind.effect, air.kind);
    try testing.expectEqualStrings("air", air.name);
    try testing.expectEqual(@as(?u32, 4), air.entity);
    try testing.expectEqualStrings("The air that light shines through takes 12.0 ms of the GPU a frame (`air` on Weather's Environment).", air.what);
    try testing.expectEqualStrings("Lower `air_quality` in the project's rendering settings, have fewer lights that shine into it or give them a shorter `range`, or turn `air` off on the Environment of Weather.", air.next);
    try testing.expectEqualStrings("atmosphere_model", found.findings[1].name);
    try testing.expectEqualStrings("Set `atmosphere_model` to `simple` on the Environment of Weather.", found.findings[1].next);
    // The settings are there under these names, and each pass has one of its own.
    try testing.expect(@hasField(@import("../project/rendering_settings.zig").Settings, "air_quality"));
    const components = @import("../components/mod.zig");
    try testing.expect(@hasField(components.Environment, "air") and @hasField(components.Environment, "atmosphere_model"));
    try testing.expect(@hasField(components.LightComponent, "range"));
    for (passes[1..], [_][]const u8{ "the light in the air (`air`)", "the air between the eye and the scene (`air`)", "the full sky (`atmosphere_model`)" }) |pass, name| {
        try testing.expectEqualStrings(name, try words.passName(arena, pass.name));
    }
}
