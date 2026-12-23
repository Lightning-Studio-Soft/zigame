//! `budget_readings.zig`: a bench holds what it measured to the budgets in
//! `project.json` and says which are passed. On a graphics card whose times
//! are exact (`frame_report_fixture.zig`).
const std = @import("std");
const api = @import("api.zig");
const budget_readings = @import("budget_readings.zig");
const ops_mod = @import("ops.zig");
const Fixture = @import("frame_report_fixture.zig").Fixture;

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const rendered: api.BenchRequest = .{ .frames = 8, .render_width = 64, .render_height = 64 };

fn setBudgets(fixture: *Fixture, settings: []const u8) !void {
    try fixture.session.ops().setPerfSettings(settings);
}

test "budgets: a bench says which it passes, in one sentence and what to do about it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // 1 ms for the scene, 6.1 for each textured model.
    for ([_][]const u8{ "Banner", "Poster" }) |name| _ = try fixture.session.ops().spawn(.{ .name = name, .components_json = "{\"MeshRenderer\":{\"mesh\":\"cube\",\"cast_shadows\":false},\"Material\":{\"base_color_texture\":\"assets/noise.png\"}}" });
    try fixture.write("assets/theme.wav", &@as([300 * 1024]u8, @splat(' ')));
    try fixture.write("scripts/game.lua", "zigame.audio.play('assets/theme.wav')\n");
    try setBudgets(&fixture, "{\"budget_ms\":10,\"memory_budget_mb\":64,\"download_budget_mb\":0.2}");

    const result = try fixture.session.ops().bench(allocator, rendered);
    defer Session.freeBenchResult(allocator, result);
    try expectEqual(@as(usize, 3), result.budgets.len);
    const frame, const memory, const download = .{ result.budgets[0], result.budgets[1], result.budgets[2] };

    // The slower side, and the CPU's without its wait for the other.
    try expectEqual(api.Budget.frame, frame.budget);
    try expect(frame.over);
    try std.testing.expectApproxEqAbs(result.gpu.?.ms_per_frame.?, frame.used, 1e-9);
    try expect(result.render_ms_per_frame > frame.used);
    var buffer: [160]u8 = undefined;
    try expectEqualStrings(try std.fmt.bufPrint(&buffer, "A frame takes 0.5 ms on the CPU and {d:.1} ms on the GPU, and the budget is 10 ms.", .{frame.used}), frame.says);
    try expectEqualStrings("`zigame perf <dir>` (the get_perf tool) says what takes it.", frame.next);

    try expectEqual(api.Budget.memory, memory.budget);
    try expect(!memory.over);
    try expectEqual(@as(f64, 64), memory.allowed);
    try std.testing.expectStringEndsWith(memory.says, ", within the memory budget of 64 MB.");
    try expectEqualStrings("", memory.next);

    try expectEqual(api.Budget.download, download.budget);
    try expect(download.over);
    // The sound, and the few KB of an empty project.
    try std.testing.expectApproxEqAbs(@as(f64, 300) / 1024, download.used, 0.05);
    try std.testing.expectStringStartsWith(download.says, "The game's own files take 3");
    try expect(std.mem.indexOf(u8, download.says, " KB in a build, and the download budget is 0.2 MB. The largest: assets/theme.wav (300 KB), ") != null);
    try std.testing.expectStringStartsWith(download.next, "Save assets/theme.wav as .ogg");
    // It says so and fails nothing: a compare is what fails a bench.
    try expect(!result.regressed);
}

test "budgets: on a busy computer the frame is held to its budget by what the game took of it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // Two milliseconds of Lua on half a processor, and pictures that stand in line.
    try fixture.write("scripts/count.lua", "function on_update(self) for step = 1, 20000 do end end\n");
    _ = try fixture.spawn("Counter", "{\"Script\":{\"path\":\"scripts/count.lua\"}}");
    const alone = try fixture.session.ops().bench(allocator, rendered);
    defer Session.freeBenchResult(allocator, alone);
    try expectEqual(@as(f64, 0), alone.other_programs_ms);
    fixture.card.sharing = 2;
    fixture.card.held_ns = 30 * std.time.ns_per_ms;
    const busy = try fixture.session.ops().bench(allocator, rendered);
    defer Session.freeBenchResult(allocator, busy);
    // What it measured is what a person waited.
    try expect(busy.render_ms_per_frame > 30 and busy.ms_per_frame > alone.ms_per_frame * 1.9);
    try std.testing.expectApproxEqAbs(30 + alone.ms_per_frame, busy.other_programs_ms, 0.1);
    try expect(budget_readings.heldUp(&busy) and !budget_readings.heldUp(&alone));
    try expect(!busy.budgets[0].over);
    try std.testing.expectApproxEqAbs(alone.budgets[0].used, busy.budgets[0].used, 0.1);
    try expectEqualStrings(alone.budgets[0].says, busy.budgets[0].says);
}

test "budgets: the first pictures are drawn cold, and are not what a frame takes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.card.cold_ns = &.{ 300 * std.time.ns_per_ms, 90 * std.time.ns_per_ms, 30 * std.time.ns_per_ms };
    var request = rendered;
    request.frames = 20;
    const result = try fixture.session.ops().bench(allocator, request);
    defer Session.freeBenchResult(allocator, result);
    const frame = result.budgets[0];
    errdefer std.debug.print("{s}\n", .{frame.says});
    try expect(!frame.over);
    // The empty scene, and its one light.
    try std.testing.expectApproxEqAbs(@as(f64, 1.05), frame.used, 0.001);
    // The bench's own mean has them in it, but for the first: no shader is
    // made in a frame that counts.
    try std.testing.expectApproxEqAbs(@as(f64, 1.05 + 120.0 / 20.0), result.gpu.?.ms_per_frame.?, 0.001);
}

test "budgets: without any set only the frame is told, and that its picture was not measured" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write("assets/theme.wav", &@as([300 * 1024]u8, @splat(' ')));
    const result = try fixture.session.ops().bench(allocator, .{ .frames = 8 });
    defer Session.freeBenchResult(allocator, result);
    try expectEqual(@as(usize, 1), result.budgets.len);
    const frame = result.budgets[0];
    try expect(frame.without_picture and !frame.over);
    try expectEqual(@as(f64, 16.6), frame.allowed);
    try expectEqualStrings("A frame takes 0.0 ms on the CPU, without its picture, within the budget of 16.6 ms.", frame.says);
    try expectEqualStrings("", frame.next);
}

test "budgets: the memory is held at the end of the run, scripts and all" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // Four megabytes a frame, kept: 32 after eight of them.
    try fixture.write("scripts/keep.lua",
        \\kept = {}
        \\function on_update(self) kept[#kept + 1] = string.rep("x", 4 * 1024 * 1024) end
    );
    _ = try fixture.session.ops().spawn(.{ .name = "Keeper", .components_json = "{\"Script\":{\"path\":\"scripts/keep.lua\"}}" });
    try setBudgets(&fixture, "{\"budget_ms\":1000,\"memory_budget_mb\":24}");
    const result = try fixture.session.ops().bench(allocator, .{ .frames = 8 });
    defer Session.freeBenchResult(allocator, result);
    const memory = result.budgets[1];
    try expect(memory.over and memory.without_picture);
    try expect(memory.used > 32 and memory.used < 40);
    try std.testing.expectStringEndsWith(memory.says, " MB beside what the graphics card holds, and the memory budget is 24 MB.");
    try expectEqualStrings("`zigame perf <dir> --memory` (get_perf with memory) says what holds it.", memory.next);
}

const readings = [_]api.BudgetReading{
    .{ .budget = .frame, .used = 32.64, .allowed = 16.6, .over = true, .says = "A frame takes 32.6 ms.", .next = "Look." },
    .{ .budget = .memory, .used = 296.02, .allowed = 1024, .over = false, .without_picture = true, .says = "It holds 296 MB.", .next = "" },
};

test "budgets: a terminal gets one row of them, then a line for each that is passed" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try budget_readings.writeText(&out.writer, &readings);
    try expectEqualStrings(
        \\  budgets      frame 32.6 of 16.6 ms, memory 296.0 of 1024 MB (no picture)
        \\OVER BUDGET: A frame takes 32.6 ms. Look.
        \\
    , out.written());
}

test "budgets: a tool gets each as fields, with words for what is passed" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try json.beginObject();
    try budget_readings.writeField(&json, &readings);
    try json.endObject();
    try expectEqualStrings(
        "{\"budgets\":[{\"budget\":\"frame\",\"ms\":32.64,\"allowed\":16.6,\"over\":true,\"says\":\"A frame takes 32.6 ms.\",\"next\":\"Look.\"}," ++
            "{\"budget\":\"memory\",\"mb\":296.02,\"allowed\":1024,\"over\":false,\"without_picture\":true}]}",
        out.written(),
    );
}
