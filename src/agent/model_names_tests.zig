//! Every family's slugs as people read them, and every unknown one as it is.
const std = @import("std");
const model_names = @import("model_names.zig");
const models = @import("models.zig");

const allocator = std.testing.allocator;

const Case = struct { []const u8, []const u8 };

fn expectNames(cases: []const Case) !void {
    for (cases) |case| {
        var buffer: [model_names.max_len]u8 = undefined;
        try std.testing.expectEqualStrings(case[1], model_names.format(&buffer, case[0]));
    }
}

test "a Claude slug is its family and version, without its date, its revision or the cloud's path" {
    try expectNames(&.{
        .{ "claude-opus-5-6", "Opus 5.6" },
        .{ "claude-fable-5-2", "Fable 5.2" },
        .{ "claude-sonnet-5-6", "Sonnet 5.6" },
        .{ "claude-haiku-5-5-20260810", "Haiku 5.5" },
        .{ "claude-sonnet-4-20250514", "Sonnet 4" },
        .{ "claude-fable-5", "Fable 5" },
        .{ "claude-opus-5-6-latest", "Opus 5.6" },
        .{ "claude-opus-5-6[1m]", "Opus 5.6 (1M)" },
        .{ "claude-haiku-5-5-20260810[1M]", "Haiku 5.5 (1M)" },
        .{ "claude-3-5-sonnet-20241022", "Sonnet 3.5" },
        .{ "claude-opus-4-1@20250805", "Opus 4.1" },
        .{ "us.anthropic.claude-opus-5-6-v1:0", "Opus 5.6" },
        .{ "anthropic/claude-sonnet-5-6", "Sonnet 5.6" },
        .{ "opus", "Opus" },
        .{ "sonnet[1m]", "Sonnet (1M)" },
    });
}

test "a GPT or Codex slug is spelled as Codex's own catalog spells it" {
    try expectNames(&.{
        .{ "gpt-5.5", "GPT-5.5" },
        .{ "gpt-6-astra", "GPT-6-Astra" },
        .{ "gpt-6.3-astra", "GPT-6.3-Astra" },
        .{ "gpt-5.5-codex", "GPT-5.5-Codex" },
        .{ "gpt-7", "GPT-7" },
        .{ "codex-auto-review", "Codex Auto Review" },
        .{ "codex-mini-latest", "Codex Mini" },
    });
}

test "a Gemini slug is its name as it is sold" {
    try expectNames(&.{
        .{ "gemini-2.5-pro", "Gemini 2.5 Pro" },
        .{ "gemini-3.8-flash", "Gemini 3.8 Flash" },
        .{ "gemini-3.5-flash-lite", "Gemini 3.5 Flash-Lite" },
        .{ "gemini-3-pro-preview", "Gemini 3 Pro Preview" },
        .{ "models/gemini-2.5-flash", "Gemini 2.5 Flash" },
    });
}

test "a slug of no known family is shown as it is, however close it looks" {
    for ([_][]const u8{
        "",                    "fake-model",        "my-proxy/llama-4",       "claude",
        "claude-",             "claude-opus",       "claude-test-sonnet",     "claude-opus-5-6-turbo",
        "claude-opus-5-6-1-2", "o3-mini",           "gpt-daybreak-blue",      "gpt-",
        "gemini-",             "gemini-experiment", "claude-20250514-opus-5", "opusplan",
        "a[1m]",               "claude-legacy-1",
    }) |slug| {
        var buffer: [model_names.max_len]u8 = undefined;
        try std.testing.expectEqualStrings(slug, model_names.format(&buffer, slug));
        try std.testing.expect(!model_names.known(slug));
    }
    // A name longer than the buffer is the slug too, never half a name.
    var small: [6]u8 = undefined;
    try std.testing.expectEqualStrings("claude-opus-5-6", model_names.format(&small, "claude-opus-5-6"));
}

test "captured: the formatter agrees with the name Codex gives every numbered model it lists" {
    for ([_][]const u8{ @embedFile("fixtures/codex_models.json"), @embedFile("fixtures/codex_models_0160.json") }) |catalog| {
        var codex = try models.parseCodexCatalog(allocator, catalog);
        defer codex.deinit();
        var checked: usize = 0;
        for (codex.models) |model| {
            if (!model_names.known(model.value)) continue;
            var buffer: [model_names.max_len]u8 = undefined;
            try std.testing.expectEqualStrings(model.display_name, model_names.format(&buffer, model.value));
            checked += 1;
        }
        try std.testing.expect(checked >= 5);
    }
}

test "captured: Claude's list names a model with its version, by its alias or by the slug a session reports" {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, @embedFile("fixtures/claude_initialize_models.json"), .{});
    defer parsed.deinit();
    var claude = try models.fromClaudeModels(allocator, parsed.value.object.get("models").?);
    defer claude.deinit();
    for ([_]Case{
        .{ "opus", "Opus 5.5" },
        .{ "fable", "Fable 5.2" },
        .{ "claude-opus-5-5", "Opus 5.5" },
        // Newer than the list: still a name.
        .{ "claude-opus-5-6", "Opus 5.6" },
        .{ "my-own-model", "my-own-model" },
    }) |case| {
        var buffer: [model_names.max_len]u8 = undefined;
        try std.testing.expectEqualStrings(case[1], claude.nameOf(&buffer, case[0]));
    }
    // The default says what it runs.
    var buffer: [model_names.max_len]u8 = undefined;
    try std.testing.expectEqualStrings("Opus 5.5", claude.defaultName(&buffer).?);
}

test "a list that names a model by its slug, or not at all, still gives a name; the CLI's own name wins otherwise" {
    const list: models.ModelList = .{ .models = &.{
        .{ .value = "gemini-2.5-pro", .display_name = "gemini-2.5-pro" },
        .{ .value = "auto", .display_name = "Auto" },
        .{ .value = "gpt-daybreak-blue-latest", .display_name = "Daybreak Blue" },
        .{ .value = "opus[1m]", .display_name = "Opus (1M context)", .resolved = "claude-opus-5-6[1m]" },
    } };
    for ([_]Case{
        .{ "gemini-2.5-pro", "Gemini 2.5 Pro" },
        .{ "auto", "Auto" },
        .{ "gpt-daybreak-blue-latest", "Daybreak Blue" },
        .{ "opus[1m]", "Opus 5.6 (1M)" },
    }) |case| {
        var buffer: [model_names.max_len]u8 = undefined;
        try std.testing.expectEqualStrings(case[1], list.nameOf(&buffer, case[0]));
    }
    var buffer: [model_names.max_len]u8 = undefined;
    try std.testing.expect(list.defaultName(&buffer) == null);
}
