//! The MCP tools for assets: importing one file or a kit, fetching from the web, credits, the asset
//! list, made sounds and music: the handlers `tools.call` dispatches to (`callTool`'s switch), each
//! one op through `ctx.ops` and its answer as the tool result's text. Split out of `tools.zig`,
//! which re-exports the public writers other doors share.
const std = @import("std");
const api = @import("../ops/api.zig");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const answer_budget = @import("answer_budget.zig");

const Stringify = std.json.Stringify;
const Context = tools.Context;
const CallError = tools.CallError;
const Args = tool_args.Args;
const writeTextBlock = tool_args.writeTextBlock;
const writeTextResult = tool_args.writeTextResult;
const writeOpsError = tool_args.writeOpsError;
const writeSentence = tool_args.writeSentence;

/// The `import_asset` tool.
pub fn importAsset(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const path = try args.requiredString("path");
    var choice: api.AssetKindChoice = .auto;
    if (try args.optionalString("kind")) |text| {
        choice = std.meta.stringToEnum(api.AssetKindChoice, text) orelse
            return args.fail("argument \"kind\" must be auto, texture, model, sound, font or hdri", .{});
    }
    const result = ctx.ops.importAsset(ctx.arena, .{
        .source_path = path,
        .kind = choice,
        .place = try args.optionalVec3("at"),
        .target = try args.optionalEntity("onto"),
        .fit_height = try optionalFitHeight(args),
        .credit = try creditArgs(args),
    }) catch |err| return writeOpsError(out, err);

    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("asset");
    try json.write(result.asset_path);
    try json.objectField("kind");
    try json.write(@tagName(result.kind));
    if (result.deduplicated) {
        try json.objectField("already_imported");
        try json.write(true);
    }
    if (result.entity) |entity| {
        try json.objectField("entity");
        try json.write(entity);
        try json.objectField("name");
        try json.write(result.entity_name);
    }
    if (result.size) |size| {
        try json.objectField("size_m");
        try json.write(size);
    }
    if (result.scale != 1) {
        try json.objectField("import_scale");
        try json.write(result.scale);
    }
    if (result.warnings.len > 0) {
        try json.objectField("notes");
        try json.beginArray();
        for (result.warnings) |line| try json.write(line);
        try json.endArray();
    }
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// The `list_assets` tool: `{"total", "by_kind", "unused", "may_be_used",
/// "uncredited", "assets": [{path, kind, used_by, may_be_used}], "more",
/// "next"}`. A lean answer (`answer_budget`): the rows stop at the budget;
/// `filter` (part of a path, any case), `kind` and `offset` read the rest, and
/// `detail` answers every row with its size, where it is named, its import
/// settings and credits.
pub fn listAssets(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const filter = (try args.optionalString("filter")) orelse "";
    const kind: ?api.AssetKind = if (try args.optionalString("kind")) |text|
        std.meta.stringToEnum(api.AssetKind, text) orelse
            return args.fail("argument \"kind\" must be texture, model, sound, font, material, hdri or other", .{})
    else
        null;
    const offset = try args.optionalU32("offset", 0);
    const detail = (try args.optionalBool("detail")) orelse false;
    const list = ctx.ops.listAssets(ctx.arena) catch |err| return writeOpsError(out, err);

    var by_kind = std.enums.EnumArray(api.AssetKind, usize).initFill(0);
    var unused: usize = 0;
    var may_be_used: usize = 0;
    var uncredited: usize = 0;
    var matched: std.ArrayList(api.AssetSummary) = .empty;
    for (list) |summary| {
        by_kind.getPtr(summary.kind).* += 1;
        if (summary.used_by == 0) unused += 1;
        if (summary.may_be_used) may_be_used += 1;
        if (summary.license.len == 0 and !summary.made) uncredited += 1;
        if (kind) |wanted| if (summary.kind != wanted) continue;
        if (!answer_budget.matches(summary.path, filter)) continue;
        try matched.append(ctx.arena, summary);
    }

    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("total");
    try json.write(list.len);
    try writeKindCounts(&json, by_kind);
    try json.objectField("unused");
    try json.write(unused);
    if (may_be_used > 0) {
        try json.objectField("may_be_used");
        try json.write(may_be_used);
    }
    try json.objectField("uncredited");
    try json.write(uncredited);
    if (filter.len > 0 or kind != null) {
        try json.objectField("matched");
        try json.write(matched.items.len);
    }
    if (offset > 0) {
        try json.objectField("offset");
        try json.write(offset);
    }
    try json.objectField("assets");
    try json.beginArray();
    const first = @min(@as(usize, offset), matched.items.len);
    var shown: usize = 0;
    for (matched.items[first..]) |summary| {
        if (!detail and document.written().len >= answer_budget.rows_chars) break;
        try json.beginObject();
        try json.objectField("path");
        try json.write(summary.path);
        try json.objectField("kind");
        try json.write(@tagName(summary.kind));
        if (detail) {
            try json.objectField("bytes");
            try json.write(summary.bytes);
        }
        try json.objectField("used_by");
        try json.write(summary.used_by);
        if (summary.may_be_used) {
            try json.objectField("may_be_used");
            try json.write(true);
        }
        if (detail) {
            if (summary.used_in.len > 0) {
                try json.objectField("used_in");
                try json.write(summary.used_in);
            }
            if (summary.has_settings) {
                try json.objectField("import_settings");
                try json.write(true);
            }
            if (summary.made) {
                try json.objectField("made");
                try json.write(true);
            }
            inline for (.{ "license", "author", "source" }) |field| {
                if (@field(summary, field).len > 0) {
                    try json.objectField(field);
                    try json.write(@field(summary, field));
                }
            }
        }
        try json.endObject();
        shown += 1;
    }
    try json.endArray();
    const rest = matched.items.len - first - shown;
    if (rest > 0) {
        try json.objectField("more");
        try json.write(rest);
    }
    if (rest > 0 or !detail) {
        try json.objectField("next");
        if (rest > 0) {
            try json.print("\"{d} of {d} shown: offset {d} answers the next; filter (part of a path) or kind narrows; detail: true answers every file with its size and credits\"", .{ shown, matched.items.len, first + shown });
        } else {
            try json.write("detail: true answers each file's size, import settings and credits");
        }
    }
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// `"by_kind": {"model": 3, ...}`, the kinds present only.
fn writeKindCounts(json: *Stringify, counts: std.enums.EnumArray(api.AssetKind, usize)) Stringify.Error!void {
    try json.objectField("by_kind");
    try json.beginObject();
    for (std.enums.values(api.AssetKind)) |kind| {
        const count = counts.get(kind);
        if (count == 0) continue;
        try json.objectField(@tagName(kind));
        try json.write(count);
    }
    try json.endObject();
}

/// `make_sound`: a sound effect from the engine's synthesiser (docs/AUDIO.md
/// → "Making sounds and music").
pub fn makeSound(ctx: Context, args: Args, out: *Stringify) CallError!void {
    var result = ctx.ops.makeSound(ctx.arena, .{
        .preset = try args.optionalString("preset") orelse "",
        .seed = try optionalSeed(args),
        .params = try args.optionalObjectJson("params") orelse "",
        .path = try args.optionalString("path") orelse "",
        .from = try args.optionalString("from") orelse "",
        .preview = try args.optionalBool("preview") orelse false,
    }) catch |err| return writeOpsError(out, err);
    defer result.deinit();
    try writeMadeAudio(ctx, out, &result, .sound);
}

/// `make_music`: a looping track from the engine's composer.
pub fn makeMusic(ctx: Context, args: Args, out: *Stringify) CallError!void {
    var result = ctx.ops.makeMusic(ctx.arena, .{
        .mood = try args.optionalString("mood") orelse "",
        .key = try args.optionalString("key") orelse "",
        .tempo = if (args.get("tempo") != null) try args.optionalF32("tempo", 0) else null,
        .bars = if (args.get("bars") != null) try args.optionalU32("bars", 0) else null,
        .intro_bars = if (args.get("intro_bars") != null) try args.optionalU32("intro_bars", 0) else null,
        .seed = try optionalSeed(args),
        .instruments = try args.optionalString("instruments") orelse "",
        .lead = try args.optionalString("lead") orelse "",
        .volume = if (args.get("volume") != null) try args.optionalF32("volume", 0) else null,
        .params = try args.optionalObjectJson("params") orelse "",
        .path = try args.optionalString("path") orelse "",
        .from = try args.optionalString("from") orelse "",
        .preview = try args.optionalBool("preview") orelse false,
    }) catch |err| return writeOpsError(out, err);
    defer result.deinit();
    try writeMadeAudio(ctx, out, &result, .music);
}

/// `remove_file`: one file nothing uses, out of the project.
pub fn removeFile(ctx: Context, args: Args, out: *Stringify) CallError!void {
    var removed = ctx.ops.removeFile(ctx.arena, .{ .path = try args.requiredString("path") }) catch |err| return writeOpsError(out, err);
    defer removed.deinit();
    var text: std.Io.Writer.Allocating = .init(ctx.arena);
    removed.say(&text.writer) catch return error.OutOfMemory;
    if (removed.refused.len > 0) return tool_args.writeErrorText(out, text.written());
    try tool_args.writeTextResult(out, text.written());
}

fn optionalSeed(args: Args) CallError!?u32 {
    if (args.get("seed") == null) return null;
    return try args.optionalU32("seed", 0);
}

/// What `make_sound` or `make_music` made: a refusal as an error result in
/// words, else the file, its recipe and what it measures.
fn writeMadeAudio(ctx: Context, out: *Stringify, result: *const api.MadeAudio, comptime kind: enum { sound, music }) CallError!void {
    if (result.refused.len > 0) {
        try out.beginObject();
        try out.objectField("content");
        try out.beginArray();
        try writeTextBlock(out, try std.fmt.allocPrint(ctx.arena, "Nothing was made: {s}", .{result.refused}));
        try out.endArray();
        try out.objectField("isError");
        try out.write(true);
        try out.endObject();
        return;
    }
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("path");
    try json.write(result.path);
    if (result.played or result.recipe.len == 0) {
        try json.objectField("preview");
        try json.write(true);
        try json.objectField("played");
        try json.write(result.played);
    } else {
        try json.objectField("recipe");
        try json.write(result.recipe);
        if (result.import_settings.len > 0) {
            try json.objectField("import_settings");
            try json.write(result.import_settings);
        }
        try json.objectField("remade");
        try json.write(result.remade);
        try json.objectField("credited");
        try json.write(result.credited);
    }
    try json.objectField(if (kind == .sound) "preset" else "mood");
    try json.write(result.preset);
    try json.objectField("seed");
    try json.write(result.seed);
    try json.objectField("seconds");
    try json.write(result.seconds);
    try json.objectField("peak");
    try json.write(result.peak);
    try json.objectField("rms");
    try json.write(result.rms);
    switch (kind) {
        .sound => {
            try json.objectField("start_hz");
            try json.write(result.start_hz);
            try json.objectField("end_hz");
            try json.write(result.end_hz);
        },
        .music => {
            try json.objectField("key");
            try json.write(result.key);
            try json.objectField("tempo");
            try json.write(result.tempo);
            try json.objectField("bars");
            try json.write(result.bars);
            try json.objectField("intro_bars");
            try json.write(result.intro_bars);
            try json.objectField("loop_start");
            try json.write(result.loop_start);
            try json.objectField("chords");
            try json.write(result.chords);
        },
    }
    try json.objectField("bytes");
    try json.write(result.bytes);
    try json.objectField("params");
    try json.beginWriteRaw();
    try json.writer.writeAll(result.params);
    json.endWriteRaw();
    if (result.warnings.len > 0) {
        try json.objectField("warnings");
        try json.write(result.warnings);
    }
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// `fit_height`, when given: a positive number of metres.
fn optionalFitHeight(args: Args) CallError!?f32 {
    if (args.get("fit_height") == null) return null;
    const height = try args.optionalF32("fit_height", 0);
    if (!(height > 0) or !std.math.isFinite(height)) return args.fail("argument \"fit_height\" is a height in metres, more than 0", .{});
    return height;
}

/// The credit arguments every asset tool shares (docs/ASSETS.md -> "Credits
/// and licences").
fn creditArgs(args: Args) CallError!api.AssetCredit {
    return .{
        .title = try args.optionalString("title") orelse "",
        .author = try args.optionalString("author") orelse "",
        .source = try args.optionalString("source") orelse "",
        .license = try args.optionalString("license") orelse "",
        .attribution = try args.optionalString("attribution") orelse "",
    };
}

/// The `import_assets` tool.
pub fn importAssets(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const paths = try args.optionalStringArray("paths") orelse return args.fail("argument \"paths\" is required: the files, folders and .zip archives to import", .{});
    if (paths.len == 0) return args.fail("argument \"paths\" names nothing to import", .{});
    var result = ctx.ops.importAssets(ctx.arena, .{
        .sources = paths,
        .into = try args.optionalString("into") orelse "",
        .kinds = try args.optionalString("kinds") orelse "",
        .within = try args.optionalString("within") orelse "",
        .fit_height = try optionalFitHeight(args),
        .credit = try creditArgs(args),
    }) catch |err| return writeOpsError(out, err);
    defer result.deinit();
    try writeImportAssetsResult(ctx, out, &result, (try args.optionalBool("detail")) orelse false);
}

/// The `fetch_asset` tool.
pub fn fetchAsset(ctx: Context, args: Args, out: *Stringify) CallError!void {
    var result = ctx.ops.fetchAsset(ctx.arena, .{
        .url = try args.requiredString("url"),
        .into = try args.optionalString("into") orelse "",
        .kinds = try args.optionalString("kinds") orelse "",
        .within = try args.optionalString("within") orelse "",
        .fit_height = try optionalFitHeight(args),
        .credit = try creditArgs(args),
    }) catch |err| return writeOpsError(out, err);
    defer result.deinit();
    try writeImportAssetsResult(ctx, out, &result, (try args.optionalBool("detail")) orelse false);
}

/// The answer of `import_assets` and `fetch_asset`: a refusal as an error
/// result in words; else, with `detail`, every file with its kind, size and
/// path and every skip, or by default the lean answer (`writeImportSummary`).
fn writeImportAssetsResult(ctx: Context, out: *Stringify, result: *const api.ImportAssetsResult, detail: bool) CallError!void {
    if (result.refused.len > 0) {
        try out.beginObject();
        try out.objectField("content");
        try out.beginArray();
        try writeTextBlock(out, try std.fmt.allocPrint(ctx.arena, "Nothing was imported: {s}", .{result.refused}));
        try out.endArray();
        try out.objectField("isError");
        try out.write(true);
        try out.endObject();
        return;
    }
    if (!detail) return writeImportSummary(ctx, out, result);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    if (result.url.len > 0) {
        try json.objectField("url");
        try json.write(result.url);
        try json.objectField("downloaded_bytes");
        try json.write(result.downloaded);
    }
    try json.objectField("folders");
    try json.write(result.folders);
    try json.objectField("files");
    try json.beginArray();
    for (result.files) |file| {
        try json.beginObject();
        try json.objectField("path");
        try json.write(file.path);
        try json.objectField("kind");
        try json.write(@tagName(file.kind));
        try json.objectField("bytes");
        try json.write(file.bytes);
        if (file.deduplicated) {
            try json.objectField("already_imported");
            try json.write(true);
        }
        if (file.dependency) {
            try json.objectField("needed_by_a_model");
            try json.write(true);
        }
        if (file.size) |size| {
            try json.objectField("size_m");
            try json.write(size);
        }
        if (file.scale != 1) {
            try json.objectField("import_scale");
            try json.write(file.scale);
        }
        try json.endObject();
    }
    try json.endArray();
    if (result.skipped.len > 0) {
        try json.objectField("skipped");
        try json.beginArray();
        for (result.skipped) |item| {
            try json.beginObject();
            try json.objectField("name");
            try json.write(item.name);
            try json.objectField("reason");
            try json.write(item.reason);
            try json.endObject();
        }
        try json.endArray();
    }
    if (result.credited.len > 0) {
        try json.objectField("credited");
        try json.write(result.credited);
    }
    if (result.warnings.len > 0) {
        try json.objectField("notes");
        try json.write(result.warnings);
    }
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// Where each section of an import's lean answer stops, as the length its
/// text has reached: the skips (one group per reason), the credits and the
/// notes before the files, which take the rest up to `answer_budget.rows_chars`.
const import_stops = struct {
    const skipped: usize = 1_100;
    const credited: usize = 1_400;
    const notes: usize = 2_000;
};

/// The lean answer of `import_assets` and `fetch_asset` (`answer_budget`):
/// `{"folders", "imported", "already_imported", "bytes", "by_kind",
/// "skipped": [{reason, count, names}], "credited", "notes", "files",
/// "more_*", "next"}` — the counts whole, each list to its stop. The models
/// the agent places are named first and the files a model needs last
/// (`ImportRank`); `list_assets` with the folder as `filter` names every file.
fn writeImportSummary(ctx: Context, out: *Stringify, result: *const api.ImportAssetsResult) CallError!void {
    var by_kind = std.enums.EnumArray(api.AssetKind, usize).initFill(0);
    var imported: usize = 0;
    var already: usize = 0;
    var bytes: u64 = 0;
    for (result.files) |file| {
        by_kind.getPtr(file.kind).* += 1;
        if (file.deduplicated) already += 1 else imported += 1;
        bytes += file.bytes;
    }
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    if (result.url.len > 0) {
        try json.objectField("url");
        try json.write(result.url);
        try json.objectField("downloaded_bytes");
        try json.write(result.downloaded);
    }
    try json.objectField("folders");
    try json.write(result.folders);
    try json.objectField("imported");
    try json.write(imported);
    if (already > 0) {
        try json.objectField("already_imported");
        try json.write(already);
    }
    try json.objectField("bytes");
    try json.write(bytes);
    try writeKindCounts(&json, by_kind);

    if (result.skipped.len > 0) {
        // One group per reason, in the order the reasons first came.
        var reasons: std.ArrayList([]const u8) = .empty;
        for (result.skipped) |item| {
            for (reasons.items) |reason| {
                if (std.mem.eql(u8, reason, item.reason)) break;
            } else try reasons.append(ctx.arena, item.reason);
        }
        try json.objectField("skipped");
        try json.beginArray();
        var groups: usize = 0;
        for (reasons.items) |reason| {
            if (document.written().len >= import_stops.skipped) break;
            try json.beginObject();
            try json.objectField("reason");
            try json.write(reason);
            var count: usize = 0;
            for (result.skipped) |item| count += @intFromBool(std.mem.eql(u8, item.reason, reason));
            try json.objectField("count");
            try json.write(count);
            try json.objectField("names");
            try json.beginArray();
            var named: usize = 0;
            for (result.skipped) |item| {
                if (named == 3) break;
                if (!std.mem.eql(u8, item.reason, reason)) continue;
                try json.write(item.name);
                named += 1;
            }
            try json.endArray();
            try json.endObject();
            groups += 1;
        }
        try json.endArray();
        if (groups < reasons.items.len) {
            try json.objectField("more_skip_reasons");
            try json.write(reasons.items.len - groups);
        }
    }
    try writeStringsUntil(&json, &document, "credited", result.credited, import_stops.credited);
    try writeStringsUntil(&json, &document, "notes", result.warnings, import_stops.notes);

    try json.objectField("files");
    try json.beginArray();
    var shown: usize = 0;
    for ([_]ImportRank{ .model, .file, .dependency }) |rank| {
        for (result.files) |file| {
            if (importRank(file) != rank) continue;
            if (document.written().len >= answer_budget.rows_chars) break;
            try json.beginObject();
            try json.objectField("path");
            try json.write(file.path);
            try json.objectField("kind");
            try json.write(@tagName(file.kind));
            if (file.deduplicated) {
                try json.objectField("already_imported");
                try json.write(true);
            }
            if (file.size) |size| {
                try json.objectField("size_m");
                try json.write(size);
            }
            if (file.scale != 1) {
                try json.objectField("import_scale");
                try json.write(file.scale);
            }
            try json.endObject();
            shown += 1;
        }
    }
    try json.endArray();
    if (shown < result.files.len) {
        try json.objectField("more_files");
        try json.write(result.files.len - shown);
    }
    try json.objectField("next");
    if (result.folders.len > 0) {
        try json.write(try std.fmt.allocPrint(ctx.arena, "list_assets with filter \"{s}\" names every file it brought; detail: true answers each file and every skipped name", .{result.folders[0]}));
    } else {
        try json.write("list_assets names every file; detail: true answers each file and every skipped name");
    }
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// The order an import's lean answer names its files in: the models the agent
/// places, then every other file it asked for, then what a model needs.
const ImportRank = enum { model, file, dependency };

fn importRank(file: api.ImportedAsset) ImportRank {
    if (file.dependency) return .dependency;
    return if (file.kind == .model) .model else .file;
}

/// `"<field>": [...]` of `items` while the answer is shorter than `stop`, then
/// `"more_<field>": n` for the rest; nothing when `items` is empty.
fn writeStringsUntil(json: *Stringify, document: *std.Io.Writer.Allocating, comptime field: []const u8, items: []const []const u8, stop: usize) Stringify.Error!void {
    if (items.len == 0) return;
    try json.objectField(field);
    try json.beginArray();
    var written: usize = 0;
    for (items) |item| {
        if (document.written().len >= stop) break;
        try json.write(item);
        written += 1;
    }
    try json.endArray();
    if (written < items.len) {
        try json.objectField("more_" ++ field);
        try json.write(items.len - written);
    }
}

/// The `credit_asset` tool.
pub fn creditAsset(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const path = try args.requiredString("path");
    const remove = try args.optionalBool("remove") orelse false;
    const credit = try creditArgs(args);
    ctx.ops.creditAsset(.{ .path = path, .credit = credit, .remove = remove }) catch |err| return writeOpsError(out, err);
    if (remove) return writeSentence(ctx, out, "Forgot the credit for {s}; CREDITS.md was written again.", .{path});
    try writeSentence(ctx, out, "Credited {s} in credits.json; CREDITS.md was written again.", .{path});
}
