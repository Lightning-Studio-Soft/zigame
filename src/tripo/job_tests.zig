//! The job record and the budget (`job.zig`).
const std = @import("std");
const job_mod = @import("job.zig");
const presets = @import("presets.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "tripo job names are folder names on every system" {
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("wooden-crate", job_mod.cleanName(&buffer, "Wooden Crate!").?);
    try expectEqualStrings("hero_head-2", job_mod.cleanName(&buffer, "../hero_head 2").?);
    try expect(job_mod.cleanName(&buffer, "../..") == null);
}

test "tripo job round-trips through job.json and refuses a task id that is not one" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const prop = presets.find("prop").?;
    const written = try job_mod.render(arena, .{
        .name = "crate",
        .preset = "prop",
        .endpoint = presets.image_endpoint,
        .options = prop.options,
        .inputs = &.{.{ .view = "image", .path = "art/refs/crate.png", .bytes = 1234, .file_token = "file_1" }},
        .expected_credits = 60,
        .task_id = "task_1",
        .submitted_unix = 1_794_000_000,
    });
    const read = try job_mod.parse(arena, written);
    try expectEqualStrings("task_1", read.task_id);
    try expectEqualStrings("v3.1-20260211", read.options.model);
    try expectEqualStrings(job_mod.terms_note, read.terms);
    try expectEqual(@as(u64, 1234), read.inputs[0].bytes);

    try std.testing.expectError(error.NotAJobFile, job_mod.parse(arena, "{\"zigame_tripo_job\":1,\"name\":\"x\",\"preset\":\"prop\",\"endpoint\":\"/x\",\"options\":{\"model\":\"m\"},\"task_id\":\"../account/balance\"}"));
    try std.testing.expectError(error.NotAJobFile, job_mod.parse(arena, "{\"name\":\"x\",\"preset\":\"prop\",\"endpoint\":\"/x\",\"options\":{\"model\":\"m\"}}"));
}

test "tripo budget is the default until the project names one, and jobs count what they cost or hold" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectEqual(job_mod.default_budget_credits, (try job_mod.readBudget(arena, null)).credits);
    try expectEqual(job_mod.default_budget_credits, (try job_mod.readBudget(arena, "{}")).credits);
    try expectEqual(@as(u32, 120), (try job_mod.readBudget(arena, try job_mod.renderBudget(arena, 120))).credits);
    for ([_][]const u8{ "", "not json", "[10]", "{\"credits\":-1}", "{\"zigame_tripo_budget\":2,\"credits\":10}" }) |text| {
        try expect((try job_mod.readBudget(arena, text)).unread.len > 0);
    }

    const prop = presets.find("prop").?;
    const base: job_mod.Job = .{ .name = "a", .preset = "prop", .endpoint = presets.image_endpoint, .options = prop.options, .expected_credits = 60 };
    var done = base;
    done.credits_used = 42.5;
    done.submitted_unix = 10;
    var running = base;
    running.status = "running";
    var failed = base;
    failed.status = "failed";
    const jobs = [_]job_mod.Job{ done, running, failed };
    try expectEqual(@as(f64, 102.5), job_mod.charged(&jobs));

    var source: []const u8 = "";
    try expectEqual(@as(u32, 43), job_mod.expectedCredits(&jobs, prop, &source));
    try expect(std.mem.indexOf(u8, source, "last job") != null);
    try expectEqual(@as(u32, 300), job_mod.expectedCredits(&jobs, presets.find("character").?, &source));
    try expect(std.mem.indexOf(u8, source, "estimate") != null);
}

test "tripo job times are written as UTC" {
    var buffer: [20]u8 = undefined;
    try expectEqualStrings("2026-11-12T10:04:05Z", job_mod.isoTime(&buffer, 1_794_477_845));
}
