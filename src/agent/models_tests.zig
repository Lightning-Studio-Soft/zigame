//! The agent picker's lists: Claude's as its `initialize` answer names them
//! (`fixtures/claude_initialize_models.json`, Claude Code 2.1.346) and its
//! aliases before that; Codex's read out of the catalog its own CLI prints
//! (`fixtures/codex_models.json` is `codex debug models --bundled` from
//! codex-cli 0.155.0-alpha.9.2 with each model's long instruction texts left
//! out; `fixtures/codex_models_0160.json` the same from 0.160.0, with only the
//! fields the picker reads); Gemini's and Antigravity's from their sessions.
const std = @import("std");
const models = @import("models.zig");

const allocator = std.testing.allocator;

test "before any Claude session, the picker offers the CLI's family aliases with the levels --effort takes" {
    var claude = try models.list(allocator, std.testing.io, .claude, null, null);
    defer claude.deinit();
    try std.testing.expectEqual(@as(usize, 4), claude.models.len);
    try std.testing.expectEqualStrings("fable", claude.models[0].value);
    try std.testing.expect(claude.contains("opus"));
    try std.testing.expect(claude.contains("sonnet"));
    try std.testing.expect(claude.contains("haiku"));
    try std.testing.expectEqual(models.Source.aliases, claude.source);
    try std.testing.expect(claude.takesEffort("opus", "xhigh"));
    try std.testing.expect(claude.takesEffort(null, "max"));
    try std.testing.expect(!claude.takesEffort("opus", "ultra"));
    // A borrowed list: `deinit` frees nothing.
    try std.testing.expect(claude.arena == null);
}

test "captured: Claude's initialize answer names its models, their descriptions and efforts, and its default apart" {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, @embedFile("fixtures/claude_initialize_models.json"), .{});
    defer parsed.deinit();
    var claude = try models.fromClaudeModels(allocator, parsed.value.object.get("models").?);
    defer claude.deinit();
    try std.testing.expectEqual(models.Source.session, claude.source);
    // `default` is no `--model` value: it is the CLI's default entry.
    try std.testing.expect(!claude.contains("default"));
    const default = claude.default.?;
    try std.testing.expectEqualStrings("Default (recommended)", default.display_name);
    try std.testing.expect(std.mem.indexOf(u8, default.description, "Opus 5.5") != null);
    const expected = [_][]const u8{ "opus", "fable", "sonnet", "haiku" };
    try std.testing.expectEqual(expected.len, claude.models.len);
    for (expected, claude.models) |want, got| try std.testing.expectEqualStrings(want, got.value);
    try std.testing.expectEqualStrings("Opus", claude.models[0].display_name);
    try std.testing.expect(std.mem.startsWith(u8, claude.models[0].description, "Opus 5.5"));
    var scratch: [models.max_efforts][]const u8 = undefined;
    const levels = claude.effortsFor("sonnet", &scratch);
    try std.testing.expectEqual(@as(usize, 5), levels.len);
    try std.testing.expectEqualStrings("xhigh", levels[3]);
}

test "a Claude model that does not support effort offers no levels" {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\[{"value":"default","displayName":"Default","supportsEffort":false},
        \\ {"value":"haiku","displayName":"Haiku","supportsEffort":false,"supportedEffortLevels":["low"]},
        \\ {"value":"--evil","displayName":"Evil"}]
    , .{});
    defer parsed.deinit();
    var claude = try models.fromClaudeModels(allocator, parsed.value);
    defer claude.deinit();
    try std.testing.expectEqual(@as(usize, 1), claude.models.len);
    var scratch: [models.max_efforts][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), claude.effortsFor("haiku", &scratch).len);
    try std.testing.expectEqual(@as(usize, 0), claude.effortsFor(null, &scratch).len);
}

test "captured: the Codex catalog yields its listed models in order and hides the hidden ones" {
    var codex = try models.parseCodexCatalog(allocator, @embedFile("fixtures/codex_models.json"));
    defer codex.deinit();
    const expected = [_][]const u8{ "gpt-6-astra", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna", "gpt-5.5" };
    try std.testing.expectEqual(expected.len, codex.listedCount());
    for (expected, codex.models[0..expected.len]) |want, got| {
        try std.testing.expectEqualStrings(want, got.value);
        try std.testing.expect(!got.hidden);
    }
    // `"visibility":"hide"` entries are the CLI's own internal models: kept
    // after the listed ones, behind "Show more".
    for (codex.models[expected.len..]) |model| try std.testing.expect(model.hidden);
    try std.testing.expect(codex.find("codex-auto-review").?.hidden);
}

test "captured 0.160: each Codex model carries its reasoning levels and default, and the default takes only the common ones" {
    var codex = try models.parseCodexCatalog(allocator, @embedFile("fixtures/codex_models_0160.json"));
    defer codex.deinit();
    try std.testing.expectEqual(@as(usize, 8), codex.listedCount());
    const astra = codex.find("gpt-6-astra").?;
    try std.testing.expectEqualStrings("GPT-6-Astra", astra.display_name);
    try std.testing.expectEqualStrings("low", astra.default_effort.?);
    try std.testing.expectEqual(@as(usize, 6), astra.efforts.len);
    try std.testing.expect(codex.takesEffort("gpt-6-astra", "ultra"));
    try std.testing.expect(!codex.takesEffort("gpt-5.5", "max"));
    // No entry names Codex's own default model, so it is offered only what
    // every listed model takes: gpt-5.5 stops at xhigh.
    var scratch: [models.max_efforts][]const u8 = undefined;
    const common = codex.effortsFor(null, &scratch);
    const expected = [_][]const u8{ "low", "medium", "high", "xhigh" };
    try std.testing.expectEqual(expected.len, common.len);
    for (expected, common) |want, got| try std.testing.expectEqualStrings(want, got);
    // A model the list does not name takes none.
    try std.testing.expectEqual(@as(usize, 0), codex.effortsFor("gpt-7", &scratch).len);
}

test "Gemini's session names its models; they take no effort" {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"availableModels":[{"modelId":"auto","name":"Auto","description":"Let Gemini CLI decide"},{"modelId":"gemini-2.5-pro","name":"gemini-2.5-pro"}],"currentModelId":"auto"}
    , .{});
    defer parsed.deinit();
    var gemini = try models.fromGeminiModels(allocator, parsed.value.object);
    defer gemini.deinit();
    try std.testing.expectEqual(@as(usize, 2), gemini.models.len);
    try std.testing.expectEqualStrings("Auto", gemini.models[0].display_name);
    try std.testing.expectEqualStrings("Let Gemini CLI decide", gemini.models[0].description);
    var scratch: [models.max_efforts][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), gemini.effortsFor("auto", &scratch).len);
}

test "captured: Antigravity CLI's session names each model once, with the levels it takes, the lowest first" {
    var lines = std.mem.tokenizeScalar(u8, @embedFile("fixtures/antigravity_open.jsonl"), '\n');
    _ = lines.next(); // the answer to `initialize`
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, lines.next().?, .{});
    defer parsed.deinit();
    var offered = try models.fromAntigravitySession(allocator, parsed.value.object.get("result").?.object);
    defer offered.deinit();
    try std.testing.expectEqual(@as(usize, 3), offered.models.len);
    try std.testing.expectEqual(models.Source.session, offered.source);
    const Case = struct { value: []const u8, name: []const u8, levels: []const []const u8, default: ?[]const u8 };
    const cases = [_]Case{
        // The one that runs, so its level is the one it is at.
        .{ .value = "gemini-4-neon", .name = "Gemini 4 Neon", .levels = &.{ "low", "medium", "high", "xhigh" }, .default = "high" },
        .{ .value = "gemini-4-carbon", .name = "Gemini 4 Carbon", .levels = &.{ "low", "medium", "high" }, .default = null },
        .{ .value = "gemini-3.1-pro", .name = "Gemini 3.1 Pro", .levels = &.{ "low", "high" }, .default = null },
    };
    for (cases) |case| {
        const model = offered.find(case.value) orelse return error.ModelMissing;
        try std.testing.expectEqualStrings(case.name, model.display_name);
        try std.testing.expectEqual(case.levels.len, model.efforts.len);
        for (case.levels, model.efforts) |want, got| try std.testing.expectEqualStrings(want, got);
        try std.testing.expectEqual(case.default == null, model.default_effort == null);
        if (case.default) |level| try std.testing.expectEqualStrings(level, model.default_effort.?);
    }
    // With no model chosen, the one it opened on, and what that one takes.
    try std.testing.expectEqualStrings("Gemini 4 Neon", offered.default.?.display_name);
    var scratch: [models.max_efforts][]const u8 = undefined;
    const levels = offered.effortsFor(null, &scratch);
    try std.testing.expectEqual(@as(usize, 4), levels.len);
    for (cases[0].levels, levels) |want, got| try std.testing.expectEqualStrings(want, got);

    // An answer that names none of it offers the program's own default.
    var bare = try models.fromAntigravitySession(allocator, .empty);
    defer bare.deinit();
    try std.testing.expectEqual(@as(usize, 0), bare.models.len);
    try std.testing.expect(bare.default == null);
}

test "an Antigravity CLI whose session names no model it runs offers the levels every model takes" {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"models":{"availableModels":[{"modelId":"one-high"},{"modelId":"one-low"},{"modelId":"two-low"},{"modelId":"two-medium"}]},
        \\ "configOptions":[{"id":"model","options":[{"value":"one","name":"One"},{"value":"two","name":"Two"}]}]}
    , .{});
    defer parsed.deinit();
    var offered = try models.fromAntigravitySession(allocator, parsed.value.object);
    defer offered.deinit();
    try std.testing.expectEqual(@as(usize, 2), offered.models.len);
    try std.testing.expect(offered.default == null);
    var scratch: [models.max_efforts][]const u8 = undefined;
    const common = offered.effortsFor(null, &scratch);
    try std.testing.expectEqual(@as(usize, 1), common.len);
    try std.testing.expectEqualStrings("low", common[0]);
}

test "an unreadable catalog, a missing CLI, and Gemini and Antigravity before a session all offer only the default" {
    var garbage = try models.parseCodexCatalog(allocator, "not json");
    defer garbage.deinit();
    try std.testing.expectEqual(@as(usize, 0), garbage.models.len);

    var wrong_shape = try models.parseCodexCatalog(allocator, "{\"models\":{}}");
    defer wrong_shape.deinit();
    try std.testing.expectEqual(@as(usize, 0), wrong_shape.models.len);

    var missing = try models.list(allocator, std.testing.io, .codex, null, null);
    defer missing.deinit();
    try std.testing.expectEqual(@as(usize, 0), missing.models.len);

    var nowhere = try models.list(allocator, std.testing.io, .codex, "Z:/no/such/codex.exe", null);
    defer nowhere.deinit();
    try std.testing.expectEqual(@as(usize, 0), nowhere.models.len);

    var gemini = try models.list(allocator, std.testing.io, .gemini, "gemini", null);
    defer gemini.deinit();
    try std.testing.expectEqual(@as(usize, 0), gemini.models.len);

    var antigravity = try models.list(allocator, std.testing.io, .antigravity, "agy", null);
    defer antigravity.deinit();
    try std.testing.expectEqual(@as(usize, 0), antigravity.models.len);
}

test "a model name or effort that could smuggle a flag into the argv is refused" {
    try std.testing.expect(models.isFlagSafe("claude-fable-5"));
    try std.testing.expect(models.isFlagSafe("sonnet[1m]"));
    try std.testing.expect(models.isFlagSafe("gpt-5.6-sol"));
    try std.testing.expect(!models.isFlagSafe(""));
    try std.testing.expect(!models.isFlagSafe("--dangerously-skip-permissions"));
    try std.testing.expect(!models.isFlagSafe("opus --verbose"));
    try std.testing.expect(!models.isFlagSafe("a\"b"));

    try std.testing.expect(models.isEffortSafe("xhigh"));
    try std.testing.expect(!models.isEffortSafe(""));
    try std.testing.expect(!models.isEffortSafe("--max"));
    try std.testing.expect(!models.isEffortSafe("high\""));
    try std.testing.expect(!models.isEffortSafe("High"));

    // …and a catalog entry that is one never reaches the list, nor a level that is.
    var hostile = try models.parseCodexCatalog(allocator,
        \\{"models":[{"slug":"--oss","visibility":"list"},{"slug":"good-1","visibility":"list","supported_reasoning_levels":[{"effort":"high\" --x"},{"effort":"low"}]}]}
    );
    defer hostile.deinit();
    try std.testing.expectEqual(@as(usize, 1), hostile.models.len);
    try std.testing.expectEqualStrings("good-1", hostile.models[0].value);
    try std.testing.expectEqual(@as(usize, 1), hostile.models[0].efforts.len);
    try std.testing.expectEqualStrings("low", hostile.models[0].efforts[0]);
}
