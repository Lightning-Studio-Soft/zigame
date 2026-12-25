//! **A kit in one call, where it came from, and the web** (docs/ASSETS.md →
//! "Importing a kit", "Credits and licences", "Fetching from the web"):
//! `import_assets`, `fetch_asset` and `credit_asset` over
//! `assets/import_kit.zig` and `assets/credits.zig`. `Session` wires them into
//! the vtable; the CLI's `zigame asset <dir> add|fetch|credit`, the MCP tools and
//! the editor's `/` rows are these three functions.
//!
//! `import_assets` and `fetch_asset` share one shape: validate what was asked
//! (a licence zigame knows, a kind list, an `https://` URL), import every file
//! (`import_kit.importKit`), register the fonts, record the credit — the one
//! given, else the licence a kit's own `License.txt` names, and for a download
//! the URL it came from — then make ONE `edit:` checkpoint. A refusal is an
//! answer (`refused`), never an error: the words reach the agent and the
//! person, not only the log.
//!
//! **The network** (docs/PRIVACY.md): `fetch_asset` is the only path here that
//! reaches it, once per call, to the URL the caller named; as a tool it asks
//! the person first (`requires_user_interaction`). Its fetcher is
//! `Session.asset_host.fetcher` — null is `update.HttpFetcher`, except in a
//! test build, where null refuses: no test reaches the network by forgetting
//! to hand in a fake.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const Session = @import("ops.zig").Session;
const kit = @import("../assets/import_kit.zig");
const model_convert = @import("../assets/model_convert.zig");
const converted_import = @import("../assets/converted_import.zig");
const packed_models = @import("../assets/compressed/at_import.zig");
const model_import = @import("model_import.zig");
const model_lights = @import("model_lights.zig");
const import_mod = @import("../assets/import.zig");
const credits_mod = @import("../assets/credits.zig");
const update = @import("../package/update.zig");
const project_fonts = @import("../project/fonts.zig");

const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.assets);
const picture = @import("../image/picture.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const sound_recipe = @import("../sound_design/recipe.zig");
const clip_file = @import("../animation/clip_file.zig");
const kept_clips = @import("../animation/kept_clips.zig");
const pose_file = @import("../animation/pose_file.zig");
const skeleton_body = @import("../physics/skeleton_body.zig");
const art_style_ops = @import("art_style_ops.zig");
const checkpoint_ops = @import("checkpoint_ops.zig");
const scene_file_ops = @import("scene_file_ops.zig");
const gltf = @import("../assets/gltf.zig");
const import_settings = @import("../assets/import_settings.zig");
const mip_chain = @import("../assets/mip_chain.zig");
const asset_usage = @import("../assets/usage.zig");
const asset_path_mod = @import("../assets/asset_path.zig");
const material_file_mod = @import("../assets/material_file.zig");
const Entity = api.Entity;
const ops_log = @import("../util/log.zig").scoped(.ops);

/// How `fetch_asset` reaches the network: the seam a test fills.
pub const Host = struct {
    /// Null is the real network (`update.HttpFetcher`) — and, in a test build,
    /// a refusal.
    fetcher: ?update.Fetcher = null,
    /// The most one download may be.
    max_download_bytes: u64 = default_max_download_bytes,
    /// What turns an FBX or an OBJ into a `.glb`; null is the one `main.zig`
    /// installed (`assets/model_convert.zig`), so a test says which it wants.
    converter: ?model_convert.Converter = null,
};

/// 512 MB: a whole kit with its previews, and short of filling a disk.
pub const default_max_download_bytes: u64 = 512 * 1024 * 1024;

/// How long one download may take before it is abandoned.
pub const download_budget_ms: u32 = 10 * 60 * 1000;

/// The `user-agent` a download sends (as its only one).
pub const user_agent = "zigame-assets/1";

/// `import_assets` (the vtable entry).
///
/// `import_assets` runs without a card (a kit in one call, docs/GAME_QUALITY.md
/// shortfall 2), so its door refuses what no card would have shown the person
/// (2026-11-18): a network or device path (`\\server\share`,
/// `//server`, `\\?\…`) is never even opened — on Windows opening one sends the
/// person's login hash to that server — and in a project opened WITHOUT
/// trusting it, nothing outside the project folder is read, so a cloned
/// project's prompt cannot copy the person's files into it.
pub fn opImportAssets(ctx: *anyopaque, allocator: Allocator, request: api.ImportAssetsRequest) api.Error!api.ImportAssetsResult {
    const session = sessionOf(ctx);
    var result = api.ImportAssetsResult{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(result.arena);
    for (request.sources) |path| {
        if (importSourceRefusal(session.project.root, session.trusted, path)) |why| {
            result.refused = try std.fmt.allocPrint(result.arena.allocator(), "{s}: {s}", .{ path, why });
            return result;
        }
    }
    const sources = try result.arena.allocator().alloc(kit.Source, request.sources.len);
    for (request.sources, sources) |path, *source| source.* = .{ .path = path };
    try run(session, &result, sources, .{
        .into = request.into,
        .kinds = request.kinds,
        .within = request.within,
        .fit_height = request.fit_height,
        .credit = request.credit,
        .checkpoint = request.checkpoint,
    });
    return result;
}

/// Why `import_assets` will not read `path`, or null (see `opImportAssets`).
pub fn importSourceRefusal(project_root: []const u8, trusted: bool, path: []const u8) ?[]const u8 {
    if (isNetworkOrDevicePath(path)) return "a network or device path is never read (copy the file to this computer first)";
    if (trusted) return null;
    if (!insideFolder(project_root, path)) return "this project was opened without trusting it, so nothing outside its folder is imported (trust it, or move the files into the project)";
    return null;
}

/// `\\server\share`, `//server/share`, `\\?\…`, `\\.\…`: anything that is not
/// a plain local path.
pub fn isNetworkOrDevicePath(path: []const u8) bool {
    if (path.len < 2) return false;
    const first = path[0];
    const second = path[1];
    return (first == '\\' or first == '/') and (second == '\\' or second == '/');
}

/// Whether `path` (absolute, or relative to the process's folder) names
/// something inside `root`, with no `..` segment and no symbolic link on the
/// way (so an untrusted project cannot read host files through a symlink).
fn insideFolder(root: []const u8, path: []const u8) bool {
    const project_mod = @import("../project/project.zig");
    const blocking_io = @import("../util/blocking_io.zig");
    var segments = std.mem.tokenizeAny(u8, path, "/\\");
    while (segments.next()) |segment| {
        if (std.mem.eql(u8, segment, "..")) return false;
    }
    if (!std.fs.path.isAbsolute(path)) return false;
    const trimmed = std.mem.trimEnd(u8, root, "/\\");
    if (path.len <= trimmed.len) return false;
    if (!std.mem.eql(u8, path[0..trimmed.len], trimmed)) return false;
    if (path[trimmed.len] != '/' and path[trimmed.len] != '\\') return false;
    if (project_mod.linkOnTheWay(blocking_io.io(), trimmed, path)) return false;
    return true;
}

/// `fetch_asset` (the vtable entry).
pub fn opFetchAsset(ctx: *anyopaque, allocator: Allocator, request: api.FetchAssetRequest) api.Error!api.ImportAssetsResult {
    const session = sessionOf(ctx);
    var result = api.ImportAssetsResult{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(result.arena);
    const arena = result.arena.allocator();
    result.url = try arena.dupe(u8, request.url);

    if (!isHttps(request.url)) {
        result.refused = "only https:// URLs are fetched: an http download could be changed on the way";
        return result;
    }
    // Everything that can be refused without the bytes is refused before
    // anything is fetched: a credit zigame could not record would leave a
    // download nobody can account for, and a kind or a height it cannot
    // honour would throw the download away.
    if (try invalidCredit(arena, request.credit)) |why| {
        result.refused = why;
        return result;
    }
    if (request.kinds.len > 0 and kit.KindFilter.parse(request.kinds) == null) {
        result.refused = try std.fmt.allocPrint(arena, "kinds: \"{s}\" names no kind; use model, texture, sound, font, hdri", .{request.kinds});
        return result;
    }
    if (request.fit_height) |height| {
        if (!(height > 0) or !std.math.isFinite(height)) {
            result.refused = "fit_height must be a positive number of metres";
            return result;
        }
    }
    var threaded: ?std.Io.Threaded = null;
    defer if (threaded) |*live| live.deinit();
    var http: update.HttpFetcher = undefined;
    const fetcher = session.asset_host.fetcher orelse blk: {
        if (builtin.is_test) {
            result.refused = "no fetcher: a test build never reaches the network (set Session.asset_host.fetcher)";
            return result;
        }
        // A private threaded Io, so the download's time budget can race it.
        threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
        http = .{ .allocator = std.heap.page_allocator, .io = threaded.?.io(), .budget_ms = download_budget_ms, .user_agent = user_agent };
        break :blk http.fetcher();
    };

    var body: std.Io.Writer.Allocating = .init(session.allocator);
    defer body.deinit();
    var guard_buffer: [64 * 1024]u8 = undefined;
    var guard = update.Guarded.init(&body.writer, session.asset_host.max_download_bytes, &guard_buffer);
    log.info("fetch_asset: downloading {s}", .{request.url});
    fetcher.fetch(request.url, &guard.writer) catch |err| {
        result.refused = try fetchWords(arena, err, request.url, session.asset_host.max_download_bytes);
        log.warn("fetch_asset: {s}", .{result.refused});
        return result;
    };
    guard.writer.flush() catch {
        result.refused = try std.fmt.allocPrint(arena, "{s} is larger than {d} MB: not kept", .{ request.url, session.asset_host.max_download_bytes >> 20 });
        return result;
    };
    const bytes = body.written();
    result.downloaded = bytes.len;

    const name = try downloadName(arena, request.url, bytes) orelse {
        result.refused = try std.fmt.allocPrint(arena, "{s} is not a file the engine imports (a .zip, or one of " ++ import_mod.extensions_text ++ "): nothing was kept", .{request.url});
        return result;
    };
    var credit = request.credit;
    // Where it came from is recorded whether or not the caller said.
    if (credit.source.len == 0) credit.source = request.url;
    try run(session, &result, &.{.{ .memory = .{ .name = name, .bytes = bytes } }}, .{
        .into = request.into,
        .kinds = request.kinds,
        .within = request.within,
        .fit_height = request.fit_height,
        .credit = credit,
        .checkpoint = request.checkpoint,
        .fetched = name,
    });
    return result;
}

/// `credit_asset` (the vtable entry).
pub fn opCreditAsset(ctx: *anyopaque, request: api.CreditAssetRequest) api.Error!void {
    const session = sessionOf(ctx);
    var diag = credits_mod.Diag{};
    var credits = credits_mod.read(session.allocator, &session.project, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.err("credit_asset: {s}: {s}", .{ credits_mod.file_name, diag.message() });
            return error.InvalidJson;
        },
    };
    defer credits.deinit();

    var caption_buffer: [256]u8 = undefined;
    var caption: []const u8 = "Wrote CREDITS.md again";
    if (!request.refresh) {
        var path_buffer: [512]u8 = undefined;
        const path = credits_mod.normalizePath(&path_buffer, request.path) orelse {
            log.err("credit_asset: \"{s}\" is not a path under assets/", .{request.path});
            return error.InvalidField;
        };
        const target = if (std.mem.endsWith(u8, path, "/")) std.mem.trimEnd(u8, path, "/") else path;
        if (request.remove) {
            if (!credits.remove(path)) {
                log.err("credit_asset: credits.json has no record for {s}", .{path});
                return error.NotFound;
            }
            caption = std.fmt.bufPrint(&caption_buffer, "Forgot the credit for {s}", .{path}) catch caption;
        } else {
            if (!session.project.exists(target)) {
                log.err("credit_asset: {s} is not in the project", .{path});
                return error.NotFound;
            }
            if (request.credit.isEmpty()) {
                log.err("credit_asset: nothing to record for {s} (give a license, author, source, title or attribution)", .{path});
                return error.InvalidField;
            }
            // A record's fields are what the caller gave, merged over the
            // record already there: crediting the author later keeps the
            // licence the import recorded.
            var entry = credits_mod.Entry{ .path = path };
            if (credits.find(path)) |existing| entry = existing.*;
            inline for (.{ "title", "author", "source", "license", "attribution" }) |field| {
                if (@field(request.credit, field).len > 0) @field(entry, field) = @field(request.credit, field);
            }
            credits.set(entry, &diag) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    log.err("credit_asset: {s}", .{diag.message()});
                    return error.InvalidField;
                },
            };
            caption = std.fmt.bufPrint(&caption_buffer, "Credited {s}", .{path}) catch caption;
        }
    }
    credits_mod.write(session.allocator, &session.project, &credits) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadOnlyProject => return error.NotSupported,
        else => {
            log.err("credit_asset: {s} not written ({s})", .{ credits_mod.file_name, @errorName(err) });
            return error.IoFailed;
        },
    };
    log.info("credit_asset: {s}", .{caption});
    if (request.checkpoint) checkpoint(session, caption);
}

// ─── The shared half ────────────────────────────────────────────────────────

const RunOptions = struct {
    into: []const u8,
    kinds: []const u8,
    within: []const u8,
    fit_height: ?f32,
    credit: api.AssetCredit,
    checkpoint: bool,
    /// The download's name, for the caption (null for an import).
    fetched: ?[]const u8 = null,
};

fn run(session: *Session, result: *api.ImportAssetsResult, sources: []const kit.Source, options: RunOptions) api.Error!void {
    const arena = result.arena.allocator();
    var filter = kit.KindFilter{};
    if (options.kinds.len > 0) {
        filter = kit.KindFilter.parse(options.kinds) orelse {
            result.refused = try std.fmt.allocPrint(arena, "kinds: \"{s}\" names no kind; use model, texture, sound, font, hdri", .{options.kinds});
            return;
        };
    }
    if (try invalidCredit(arena, options.credit)) |why| {
        result.refused = why;
        return;
    }
    if (sources.len == 0) {
        result.refused = "no file, folder or archive given";
        return;
    }
    if (options.checkpoint) for (sources) |source| {
        // A packed model of the project's own is about to be converted where it is.
        if (source != .path) continue;
        _ = try packed_models.within(arena, &session.project, source.path) orelse continue;
        checkpoint(session, "Before importing files that are in the project");
        break;
    };

    var diag = kit.Diag{};
    var report = kit.importKit(session.allocator, &session.project, sources, .{
        .into = if (options.into.len > 0) options.into else null,
        .kinds = filter,
        .within = if (options.within.len > 0) options.within else null,
        .fit_height = options.fit_height,
        .converter = model_import.converterOf(session),
    }, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadOnlyProject => {
            result.refused = "this project is open read-only";
            return;
        },
        else => {
            result.refused = try arena.dupe(u8, diag.message());
            log.warn("import_assets refused: {s}", .{result.refused});
            return;
        },
    };
    defer report.deinit();

    var warnings: std.ArrayList([]const u8) = .empty;
    for (report.warnings) |line| try warnings.append(arena, try arena.dupe(u8, line));
    if (session.renderer) |live| {
        for (report.placed) |placed| {
            if (placed.replaced) live.invalidateAsset(placed.path);
        }
    }
    try registerFonts(session, arena, &report, &warnings);
    const credited = try recordCredits(session, arena, &report, options.credit, &warnings);

    // The answer, in the caller's arena.
    result.folders = try dupeAll(arena, report.folders);
    const files = try arena.alloc(api.ImportedAsset, report.placed.len);
    for (report.placed, files) |placed, *file| {
        file.* = .{
            .path = try arena.dupe(u8, placed.path),
            .kind = if (placed.kind) |kind| assetKindOf(kind) else .other,
            .bytes = placed.bytes,
            .deduplicated = placed.deduplicated,
            .dependency = placed.dependency,
            .size = placed.size,
            .scale = placed.scale,
        };
    }
    result.files = files;
    const skipped = try arena.alloc(api.SkippedAsset, report.skipped.len);
    for (report.skipped, skipped) |item, *out| out.* = .{ .name = try arena.dupe(u8, item.name), .reason = try arena.dupe(u8, item.reason) };
    result.skipped = skipped;
    result.warnings = warnings.items;
    result.credited = credited;

    const written = report.written();
    log.info("import_assets: {d} file(s) written, {d} already here, {d} skipped", .{ written, report.placed.len - written, report.skipped.len });
    if (!options.checkpoint or (written == 0 and credited.len == 0)) return;
    var caption_buffer: [256]u8 = undefined;
    const caption = if (options.fetched) |name|
        std.fmt.bufPrint(&caption_buffer, "Fetched {s} ({d} file(s))", .{ std.fs.path.basename(name), written }) catch "Fetched an asset"
    else if (report.folders.len == 1)
        std.fmt.bufPrint(&caption_buffer, "Imported {s} ({d} file(s))", .{ std.fs.path.basenamePosix(report.folders[0]), written }) catch "Imported a kit"
    else
        std.fmt.bufPrint(&caption_buffer, "Imported {d} file(s)", .{written}) catch "Imported assets";
    checkpoint(session, caption);
}

/// Fonts are registered in `project.json` as `import_asset` registers one —
/// unless the name already means another file.
fn registerFonts(session: *Session, arena: Allocator, report: *const kit.Report, warnings: *std.ArrayList([]const u8)) api.Error!void {
    var registered = false;
    for (report.placed) |placed| {
        if (placed.kind != .font) continue;
        var name_buffer: [import_mod.max_name_len]u8 = undefined;
        const name = import_mod.suggestedEntityName(&name_buffer, std.fs.path.basenamePosix(placed.path));
        if (session.project.manifest().fontPath(name)) |existing| {
            if (!std.mem.eql(u8, existing, placed.path)) {
                try warnings.append(arena, try std.fmt.allocPrint(arena, "a font called \"{s}\" already names {s}; {s} was copied but not registered", .{ name, existing, placed.path }));
            }
            continue;
        }
        session.project.setFont(session.allocator, name, placed.path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try warnings.append(arena, try std.fmt.allocPrint(arena, "{s} was copied but not registered as a font ({s})", .{ placed.path, @errorName(err) }));
                continue;
            },
        };
        registered = true;
        try warnings.append(arena, try std.fmt.allocPrint(arena, "the font is registered as \"{s}\"; set Label.font to it", .{name}));
    }
    // The HUD's registry is process state: add the new faces so a Label can
    // name the font without reopening the project — and free none, since a
    // live overlay may be drawing with the bytes it holds (project/fonts.zig).
    if (registered) _ = project_fonts.refreshProject(session.allocator, &session.project, session.fonts_held);
}

/// The credit for each place `report` says one belongs: the caller's, with
/// the licence a kit's own licence file names when the caller gave none.
/// Returns the paths recorded.
fn recordCredits(session: *Session, arena: Allocator, report: *const kit.Report, credit: api.AssetCredit, warnings: *std.ArrayList([]const u8)) api.Error![]const []const u8 {
    var to_record: std.ArrayList(credits_mod.Entry) = .empty;
    for (report.credit_paths) |path| {
        var entry = credits_mod.Entry{
            .path = path,
            .title = credit.title,
            .author = credit.author,
            .source = credit.source,
            .license = credit.license,
            .attribution = credit.attribution,
        };
        for (report.detected) |found| {
            if (!std.mem.eql(u8, found.folder, path)) continue;
            if (entry.license.len == 0) {
                entry.license = found.license;
                try warnings.append(arena, try std.fmt.allocPrint(arena, "{s}: licence {s}, read from the kit's {s}", .{ path, found.license, found.file }));
            } else if (credits_mod.findLicense(entry.license)) |given| {
                if (!std.mem.eql(u8, given.id, found.license)) {
                    try warnings.append(arena, try std.fmt.allocPrint(arena, "{s}: you said {s}; the kit's {s} says {s}", .{ path, given.id, found.file, found.license }));
                }
            }
        }
        const empty = entry.title.len == 0 and entry.author.len == 0 and entry.source.len == 0 and entry.license.len == 0 and entry.attribution.len == 0;
        if (!empty) try to_record.append(arena, entry);
    }
    if (to_record.items.len == 0) return &.{};

    var diag = credits_mod.Diag{};
    var credits = credits_mod.read(session.allocator, &session.project, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try warnings.append(arena, try std.fmt.allocPrint(arena, "{s} could not be read ({s}); no credit was recorded", .{ credits_mod.file_name, diag.message() }));
            return &.{};
        },
    };
    defer credits.deinit();
    var recorded: std.ArrayList([]const u8) = .empty;
    for (to_record.items) |entry| {
        credits.set(entry, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try warnings.append(arena, try std.fmt.allocPrint(arena, "{s}: credit not recorded ({s})", .{ entry.path, diag.message() }));
                continue;
            },
        };
        try recorded.append(arena, try arena.dupe(u8, entry.path));
    }
    credits_mod.write(session.allocator, &session.project, &credits) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try warnings.append(arena, try std.fmt.allocPrint(arena, "{s} not written ({s})", .{ credits_mod.file_name, @errorName(err) }));
            return &.{};
        },
    };
    for (recorded.items) |path| {
        if (credits.covering(path)) |entry| {
            if (entry.lacksAttribution()) {
                try warnings.append(arena, try std.fmt.allocPrint(arena, "{s} is {s}, which needs attribution: record the author with credit_asset", .{ path, entry.license }));
            }
        }
    }
    return recorded.items;
}

/// Why `credit` cannot be recorded (an unknown licence, a field with a line
/// break), or null when it can.
fn invalidCredit(arena: Allocator, credit: api.AssetCredit) error{OutOfMemory}!?[]const u8 {
    if (credit.isEmpty()) return null;
    var scratch = credits_mod.Credits.init(arena);
    defer scratch.deinit();
    var diag = credits_mod.Diag{};
    scratch.set(.{
        .path = "assets/x",
        .title = credit.title,
        .author = credit.author,
        .source = credit.source,
        .license = credit.license,
        .attribution = credit.attribution,
    }, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try arena.dupe(u8, diag.message()),
    };
    return null;
}

fn checkpoint(session: *Session, caption: []const u8) void {
    const done = session.ops().checkpoint(session.allocator, .{ .summary = caption, .kind = .direct_edit }) catch |err| {
        log.warn("assets: no checkpoint ({s}); the files are still there", .{@errorName(err)});
        return;
    };
    Session.freeCheckpointResult(session.allocator, done);
}

fn sessionOf(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

fn dupeAll(arena: Allocator, items: []const []const u8) error{OutOfMemory}![]const []const u8 {
    const out = try arena.alloc([]const u8, items.len);
    for (items, out) |item, *copy| copy.* = try arena.dupe(u8, item);
    return out;
}

fn assetKindOf(kind: import_mod.Kind) api.AssetKind {
    return switch (kind) {
        .texture => .texture,
        .model => .model,
        .sound => .sound,
        .font => .font,
        .hdri => .hdri,
    };
}

// ─── Fetching ───────────────────────────────────────────────────────────────

/// Whether `url` is `https://` (any case in the scheme).
pub fn isHttps(url: []const u8) bool {
    const scheme = "https://";
    return url.len > scheme.len and std.ascii.eqlIgnoreCase(url[0..scheme.len], scheme);
}

fn fetchWords(arena: Allocator, err: update.FetchError, url: []const u8, limit: u64) error{OutOfMemory}![]const u8 {
    return switch (err) {
        error.Timeout => std.fmt.allocPrint(arena, "{s} did not answer in time: try again", .{url}),
        error.WriteFailed => std.fmt.allocPrint(arena, "{s} is larger than {d} MB: not kept", .{ url, limit >> 20 }),
        error.OutOfMemory => error.OutOfMemory,
        error.BadUrl => std.fmt.allocPrint(arena, "\"{s}\" is not a URL", .{url}),
        error.FetchFailed => std.fmt.allocPrint(arena, "{s} could not be downloaded (see the log): check the address and the connection", .{url}),
    };
}

/// The name a download is imported under: the URL's last path segment
/// (percent-decoded, query and fragment dropped), with the extension its
/// bytes prove when the URL names none the engine imports. Null when neither
/// says what it is.
pub fn downloadName(arena: Allocator, url: []const u8, bytes: []const u8) error{OutOfMemory}!?[]const u8 {
    var path = url;
    if (std.mem.indexOf(u8, path, "://")) |at| path = path[at + 3 ..];
    if (std.mem.indexOfAny(u8, path, "?#")) |end| path = path[0..end];
    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
    const segment = if (slash) |at| path[at + 1 ..] else "";
    var decoded: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < segment.len) : (index += 1) {
        if (segment[index] == '%' and index + 2 < segment.len) {
            if (std.fmt.parseInt(u8, segment[index + 1 .. index + 3], 16)) |byte| {
                if (byte >= 0x20 and byte != '/' and byte != '\\' and byte != 0x7f) try decoded.append(arena, byte);
                index += 2;
                continue;
            } else |_| {}
        }
        try decoded.append(arena, segment[index]);
    }
    const name: []const u8 = if (decoded.items.len > 0) decoded.items else "download";
    if (std.ascii.endsWithIgnoreCase(name, ".zip") or import_mod.classify(name) != null or model_convert.formatOf(name) != null) return name;
    const extension = sniff(bytes) orelse return null;
    return try std.fmt.allocPrint(arena, "{s}{s}", .{ name, extension });
}

/// The extension a file's first bytes prove, or null.
fn sniff(bytes: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, bytes, "PK\x03\x04") or std.mem.startsWith(u8, bytes, "PK\x05\x06")) return ".zip";
    if (picture.formatOf(bytes)) |format| return switch (format) {
        .png => ".png",
        .jpeg => ".jpg",
    };
    if (std.mem.startsWith(u8, bytes, "glTF")) return ".glb";
    if (std.mem.startsWith(u8, bytes, "Kaydara FBX Binary") or std.mem.startsWith(u8, bytes, "; FBX ")) return ".fbx";
    if (std.mem.startsWith(u8, bytes, "OggS")) return ".ogg";
    if (bytes.len >= 12 and std.mem.startsWith(u8, bytes, "RIFF") and std.mem.eql(u8, bytes[8..12], "WAVE")) return ".wav";
    if (std.mem.startsWith(u8, bytes, "#?RADIANCE") or std.mem.startsWith(u8, bytes, "#?RGBE")) return ".hdr";
    if (std.mem.startsWith(u8, bytes, "OTTO")) return ".otf";
    if (std.mem.startsWith(u8, bytes, "\x00\x01\x00\x00") or std.mem.startsWith(u8, bytes, "true") or std.mem.startsWith(u8, bytes, "ttcf")) return ".ttf";
    return null;
}

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// Log the detail of a failure (in the `ops` scope) and return its `api.Error`.
fn opsFail(comptime what: []const u8, detail: anytype, mapped: api.Error) api.Error {
    ops_log.err(what ++ ": {s}", .{detail});
    return mapped;
}

// ─── Assets (docs/ASSETS.md) ─────────────────────────────────────────

/// Side of the `plane` primitive in metres. The renderer owns the mesh
/// (`gpu/world_renderer.plane_size`) and the core layer cannot import it,
/// so the one place that needs the number states it and the test below
/// pins the two together.
pub const world_plane_size: f32 = 10.0;

/// How far above the drop point a picture dropped into a 3D scene sits.
/// A drop point is a SURFACE, so a plane laid exactly on it z-fights with
/// whatever it was dropped onto — a millimetre is under any camera's
/// notice and above the depth buffer's.
pub const decal_lift: f32 = 0.001;

/// The whole import, in the order that makes each step's failure cheap:
/// resolve the kind, read the source, prove the bytes are that kind, copy
/// (or find the copy already there), write a sidecar when the import
/// decided something, make the entity, checkpoint.
pub fn opImportAsset(ctx: *anyopaque, allocator: Allocator, request: api.ImportAssetRequest) api.Error!api.ImportResult {
    const self = from(ctx);
    var warnings: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (warnings.items) |line| allocator.free(line);
        warnings.deinit(allocator);
    }

    if (request.target) |target| {
        if (!self.world.isAlive(target)) return opsFail("import_asset", "the target entity is not alive", error.NotFound);
    }
    if (request.source_path.len == 0) return opsFail("import_asset", "no file given", error.InvalidField);
    if (request.fit_height) |height| {
        if (!(height > 0) or !std.math.isFinite(height)) return opsFail("import_asset", "fit_height must be a positive number of metres", error.InvalidField);
    }
    // A credit zigame could not record is refused before anything is copied.
    if (!request.credit.isEmpty() and request.credit.license.len > 0 and credits_mod.findLicense(request.credit.license) == null) {
        ops_log.err("import_asset: \"{s}\" is not a licence zigame knows; use one of {s}", .{ request.credit.license, credits_mod.license_list });
        return error.InvalidField;
    }

    const converting = (request.kind == .auto or request.kind == .model) and model_import.converts(self, request.source_path);
    const kind = if (converting) import_mod.Kind.model else import_mod.resolveKind(importKindChoice(request.kind), request.source_path) orelse
        return opsFail("import_asset: not a file type this engine knows (" ++ import_mod.extensions_text ++ ")", request.source_path, error.InvalidField);

    // A model that is in the project already is converted where it is.
    const in_project: ?[]u8 = if (kind == .model and !converting) try packed_models.within(self.allocator, &self.project, request.source_path) else null;
    defer if (in_project) |path| self.allocator.free(path);
    const read_from = if (in_project) |path| try self.resolveInside(path) else try self.allocator.dupe(u8, request.source_path);
    defer self.allocator.free(read_from);

    const source_bytes = import_mod.readSource(self.allocator, read_from) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooLarge => return opsFail("import_asset: file is too large", request.source_path, error.InvalidField),
        error.SourceUnreadable => return opsFail("import_asset: cannot read", request.source_path, error.NotFound),
    };
    defer self.allocator.free(source_bytes);

    // An FBX, an OBJ or a packed glTF goes on as the `.glb` it becomes
    // (docs/ASSETS.md → "FBX and OBJ", "Compressed models"); what the
    // conversion says is said with the rest.
    var convert_arena = std.heap.ArenaAllocator.init(self.allocator);
    defer convert_arena.deinit();
    const conversion: ?model_convert.Result = if (converting)
        try model_import.convert(self, convert_arena.allocator(), request.source_path, source_bytes)
    else if (kind == .model)
        try model_import.unpack(convert_arena.allocator(), read_from, source_bytes)
    else
        null;
    const bytes = if (conversion) |result| result.glb else source_bytes;
    if (conversion) |result| {
        try appendWarning(allocator, &warnings, "{s} {s}", .{ std.fs.path.basename(request.source_path), result.said });
        for (result.warnings) |line| try appendWarning(allocator, &warnings, "{s}", .{line});
    }

    var refusal = gltf.Diag{};
    var inspected = import_mod.inspectDiag(self.allocator, kind, if (conversion != null) "model.glb" else request.source_path, bytes, &refusal) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidAsset => {
            // A model or a picture says why in its own words: which external
            // URI leaves its folder, which accessor overruns, a CMYK JPEG.
            if (refusal.message().len > 0) {
                ops_log.err("import_asset: {s}: {s}", .{ request.source_path, refusal.message() });
                return error.InvalidField;
            }
            return opsFail("import_asset: the file is not the kind it claims to be", request.source_path, error.InvalidField);
        },
    };

    // A file that says what its unit is leaves nothing to guess.
    const metres = if (conversion) |result| result.metres else false;
    if (metres) inspected.unit_scale = 1;

    var replaced = false;
    const placement = placed: {
        if (conversion != null and in_project != null) {
            try saveBefore(self, allocator, request, in_project.?);
            packed_models.replace(self.allocator, &self.project, in_project.?, bytes) catch |err| break :placed err;
            replaced = true;
            break :placed import_mod.Placement{ .path = try self.allocator.dupe(u8, in_project.?), .deduplicated = false };
        }
        if (conversion == null) break :placed import_mod.place(self.allocator, &self.project, kind, std.fs.path.basename(request.source_path), bytes);
        const placed = converted_import.place(self.allocator, &self.project, .{ .source_path = request.source_path, .bytes = bytes }) catch |err| break :placed err;
        replaced = placed.outcome == .replaced;
        break :placed import_mod.Placement{ .path = placed.path, .deduplicated = placed.outcome == .same };
    } catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadOnlyProject => return opsFail("import_asset", "this project is open read-only", error.NotSupported),
        error.WriteFailed => return opsFail("import_asset: cannot write into assets/", request.source_path, error.IoFailed),
    };
    defer self.allocator.free(placement.path);
    const asset_rel = try allocator.dupe(u8, placement.path);
    errdefer allocator.free(asset_rel);
    // What the import decides about a model's size goes in its SIDECAR,
    // so every use of the file is that size — a MeshRenderer the agent
    // writes by hand as much as the entity a drop makes (the baseline's
    // fox came in a hundred times too big that way). A model already in
    // the project keeps the scale it has, unless `fit_height` asks again.
    var written_scale: f32 = 1;
    if (replaced) {
        if (in_project == null) try appendWarning(allocator, &warnings, "{s} is replaced by what the new {s} makes; its import settings stay, and so does everything that uses it", .{ placement.path, std.fs.path.basename(request.source_path) });
        if (self.renderer) |live| live.invalidateAsset(placement.path);
    }
    if (kind == .model and (!(placement.deduplicated or replaced) or request.fit_height != null)) {
        const scale = if (request.fit_height) |height|
            (if (inspected.extent()[1] > 0) height / inspected.extent()[1] else 1)
        else
            inspected.unit_scale;
        if (scale != 1 and std.math.isFinite(scale) and scale > 0) {
            var settings = import_settings.read(self.allocator, &self.project, placement.path);
            settings.scale = scale;
            if (import_settings.write(self.allocator, &self.project, placement.path, settings)) {
                written_scale = scale;
                if (self.renderer) |live| live.invalidateAsset(placement.path);
            } else |_| {
                ops_log.warn("{s}: import settings not written", .{placement.path});
            }
        }
    }
    // The same bytes may already be in the project WITH a sidecar: the
    // model is measured as it will load, so its scale is not applied twice.
    var info = if (kind == .model)
        inspected.withImport(import_settings.read(self.allocator, &self.project, placement.path).modelImport())
    else
        inspected;
    if (metres) info.unit_scale = 1;

    if (kind == .model and conversion == null and !placement.deduplicated) {
        const brought = import_mod.placeDependencies(self.allocator, &self.project, read_from, placement.path, bytes) catch
            import_mod.Dependencies{};
        if (brought.copied > 0) try appendWarning(allocator, &warnings, "copied {d} file(s) the model needs next to it", .{brought.copied});
        if (brought.missing > 0) try appendWarning(allocator, &warnings, "{d} file(s) the model references are missing; it will draw untextured", .{brought.missing});
    }

    // What the import DECIDED goes in the sidecar, so it is visible and
    // editable rather than hidden in the engine's head.
    var settings = import_settings.Settings{};
    var sheet: ?import_settings.SpriteSheet.Grid = null;
    var left_out = inspected.notes.lines();
    while (left_out.next()) |line| try appendWarning(allocator, &warnings, "{s}", .{line});
    if (kind == .texture) {
        if (import_mod.turnNote(bytes)) |note| try appendWarning(allocator, &warnings, "{s}", .{note});
        if (mip_chain.TooBig.of(inspected.width, inspected.height)) |big| try appendWarning(allocator, &warnings, "{f}", .{big});
    }
    if (kind == .texture and !placement.deduplicated) {
        var image = picture.decode(self.allocator, bytes) catch null;
        if (image) |*decoded| {
            defer decoded.deinit(self.allocator);
            if (import_settings.detectGrid(decoded)) |grid| {
                sheet = grid;
                settings.sprite_sheet = .{ .grid = grid };
                // A mip of a sheet blends neighbouring cells into each
                // other, which is the one artefact nobody ever wants.
                settings.mipmaps = false;
                try appendWarning(allocator, &warnings, "detected a {d}x{d} sprite sheet; mipmaps are off for it", .{ grid.columns, grid.rows });
            }
        }
        if (!settings.isDefault()) {
            import_settings.write(self.allocator, &self.project, placement.path, settings) catch {
                ops_log.warn("{s}: import settings not written", .{placement.path});
            };
        }
    }
    if (kind == .model and written_scale != 1) {
        if (request.fit_height) |height| {
            try appendWarning(allocator, &warnings, "the model measures {d:.2} units tall; its import settings scale it by {d}, so it stands {d:.2} m wherever it is used", .{ inspected.extent()[1], written_scale, height });
        } else {
            try appendWarning(allocator, &warnings, "the model measures {d:.0} units across, so it was read as {s}; its import settings scale it by {d}, so it stands {d:.2} m tall wherever it is used", .{
                inspected.largestExtent(),
                import_mod.unitNameFor(written_scale),
                written_scale,
                info.extent()[1],
            });
        }
    } else if (kind == .model and info.unit_scale != 1) {
        try appendWarning(allocator, &warnings, "the model measures {d:.0} units across, so it was read as {s} and scaled by {d}", .{
            info.largestExtent(),
            import_mod.unitNameFor(info.unit_scale),
            info.unit_scale,
        });
    }

    var name_buffer: [import_mod.max_name_len]u8 = undefined;
    const suggested = import_mod.suggestedEntityName(&name_buffer, std.fs.path.basename(request.source_path));

    const entity = importIntoWorld(self, allocator, kind, asset_rel, info, sheet, suggested, request, &warnings) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |narrow| return narrow,
    };
    if (kind == .model and request.target == null) if (entity) |made| {
        const root = import_settings.read(self.allocator, &self.project, placement.path).modelImport().rootMatrix();
        const lights = try model_lights.place(self, made, bytes, root);
        if (lights.count > 0) try appendWarning(allocator, &warnings, "{d} light(s) came with it, as entities under it", .{lights.count});
        if (lights.suns > 0) try appendWarning(allocator, &warnings, "its sun was left out, because the scene has one", .{});
        if (lights.over > 0) try appendWarning(allocator, &warnings, "{d} of its lights were left out: an entity holds at most {d} others", .{ lights.over, lights.count });
    } else if (!placement.deduplicated) {
        const lights = try model_lights.count(self.allocator, bytes);
        if (lights > 0) try appendWarning(allocator, &warnings, "it holds {d} light(s), which come in only when the import is told where it stands", .{lights});
    };
    // A model or picture stood in the scene wears the project's art
    // style, like anything spawned (docs/RENDERING.md -> "Art styles").
    if (entity) |made| {
        if (request.target == null) art_style_ops.styleNew(self, made, null);
    }
    const entity_name: []const u8 = if (entity) |made|
        try allocator.dupe(u8, self.world.getName(made) orelse "")
    else
        try allocator.dupe(u8, "");
    errdefer allocator.free(entity_name);

    if (!request.credit.isEmpty()) try recordImportCredit(self, allocator, asset_rel, request.credit, &warnings);
    const size: ?[3]f32 = if (kind == .model) info.extent() else null;

    if (request.checkpoint) {
        // A sky is not "imported as Environment": it is the scene's sky.
        const caption = if (kind == .hdri and entity != null)
            try std.fmt.allocPrint(allocator, "Set the sky to {s}", .{std.fs.path.basename(asset_rel)})
        else if (entity_name.len > 0)
            try std.fmt.allocPrint(allocator, "Imported {s} as {s}", .{ std.fs.path.basename(asset_rel), entity_name })
        else
            try std.fmt.allocPrint(allocator, "Imported {s}", .{std.fs.path.basename(asset_rel)});
        defer allocator.free(caption);
        if (checkpoint_ops.opCheckpoint(ctx, allocator, .{ .summary = caption, .kind = .direct_edit })) |done| {
            Session.freeCheckpointResult(allocator, done);
        } else |err| {
            ops_log.warn("import: no checkpoint ({s}); the file is still imported", .{@errorName(err)});
        }
    }
    var result = try finishImport(asset_rel, kind, entity, entity_name, placement.deduplicated, &warnings, allocator);
    result.size = size;
    result.scale = written_scale;
    return result;
}

/// The credit `import_asset` was given, on the file it imported, in
/// `credits.json` (docs/ASSETS.md → "Credits and licences"). A credit
/// that cannot be written is a warning: the file is imported either way.
fn recordImportCredit(self: *Session, allocator: Allocator, asset_rel: []const u8, credit: api.AssetCredit, warnings: *std.ArrayList([]const u8)) api.Error!void {
    var diag = credits_mod.Diag{};
    var credits = credits_mod.read(self.allocator, &self.project, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return appendWarning(allocator, warnings, "credits.json could not be read ({s}); no credit was recorded", .{diag.message()}),
    };
    defer credits.deinit();
    credits.set(.{
        .path = asset_rel,
        .title = credit.title,
        .author = credit.author,
        .source = credit.source,
        .license = credit.license,
        .attribution = credit.attribution,
    }, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return appendWarning(allocator, warnings, "credit not recorded: {s}", .{diag.message()}),
    };
    credits_mod.write(self.allocator, &self.project, &credits) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return appendWarning(allocator, warnings, "credits.json not written ({s})", .{@errorName(err)}),
    };
    if (credits.covering(asset_rel)) |entry| {
        if (entry.lacksAttribution()) try appendWarning(allocator, warnings, "{s} is {s}, which needs attribution: record the author", .{ asset_rel, entry.license });
    }
}

/// The packed file as it was, in the project's history, before its plain copy
/// takes its place.
fn saveBefore(self: *Session, allocator: Allocator, request: api.ImportAssetRequest, path: []const u8) error{OutOfMemory}!void {
    if (!request.checkpoint) return;
    const caption = try std.fmt.allocPrint(allocator, "Before converting {s}", .{std.fs.path.basename(path)});
    defer allocator.free(caption);
    if (checkpoint_ops.opCheckpoint(self, allocator, .{ .summary = caption, .kind = .direct_edit })) |done| {
        Session.freeCheckpointResult(allocator, done);
    } else |err| {
        ops_log.warn("import: no checkpoint before converting {s} ({s})", .{ path, @errorName(err) });
    }
}

fn finishImport(
    asset_rel: []const u8,
    kind: import_mod.Kind,
    entity: ?Entity,
    entity_name: []const u8,
    deduplicated: bool,
    warnings: *std.ArrayList([]const u8),
    allocator: Allocator,
) api.Error!api.ImportResult {
    ops_log.info("imported {s}{s}", .{ asset_rel, if (deduplicated) " (already in the project)" else "" });
    return .{
        .asset_path = asset_rel,
        .kind = assetKindOf(kind),
        .entity = entity,
        .entity_name = entity_name,
        .deduplicated = deduplicated,
        .warnings = try warnings.toOwnedSlice(allocator),
    };
}

fn appendWarning(allocator: Allocator, warnings: *std.ArrayList([]const u8), comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
    const line = try std.fmt.allocPrint(allocator, fmt, args);
    errdefer allocator.free(line);
    try warnings.append(allocator, line);
    ops_log.info("import: " ++ fmt, args);
}

/// The contract's kind choice as the importer spells it. Two enums rather
/// than one because `api.zig` may not import the assets layer: the ops
/// contract is the shared vocabulary, not a re-export of the engine.
fn importKindChoice(choice: api.AssetKindChoice) import_mod.KindChoice {
    return switch (choice) {
        .auto => .auto,
        .texture => .texture,
        .model => .model,
        .sound => .sound,
        .font => .font,
        .hdri => .hdri,
    };
}

/// Make (or change) the entity an import asks for. Null when the caller
/// gave neither `place` nor `target`, or when the kind is not an entity at
/// all (a font).
fn importIntoWorld(
    self: *Session,
    allocator: Allocator,
    kind: import_mod.Kind,
    asset_rel: []const u8,
    info: import_mod.Info,
    sheet: ?import_settings.SpriteSheet.Grid,
    suggested_name: []const u8,
    request: api.ImportAssetRequest,
    warnings: *std.ArrayList([]const u8),
) api.Error!?Entity {
    if (kind == .font) {
        self.project.setFont(self.allocator, suggested_name, asset_rel) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ReservedFontName => return opsFail("import_asset: sans and mono are the engine's own faces; rename the file", suggested_name, error.InvalidField),
            error.InvalidFontName => return opsFail("import_asset: not a usable font name", suggested_name, error.InvalidField),
            else => return opsFail("import_asset: project.json not updated", @errorName(err), error.IoFailed),
        };
        // The registry the HUD overlays read is process state; add the new
        // face so a Label can name the font without reopening the project,
        // freeing none — a live overlay may be drawing with the bytes it
        // holds (project/fonts.zig).
        _ = project_fonts.refreshProject(self.allocator, &self.project, self.fonts_held);
        try appendWarning(allocator, warnings, "the font is registered as \"{s}\"; set Label.font to it", .{suggested_name});
        return null;
    }
    if (kind == .hdri) return importSky(self, allocator, asset_rel, info, request, warnings);
    if (request.target == null and request.place == null) return null;

    const at: math.Vec = if (request.place) |point| math.vec3(point[0], point[1], point[2]) else math.vec3(0, 0, 0);
    return switch (kind) {
        .texture => try importTexture(self, asset_rel, info, sheet, suggested_name, request.target, at, request.place != null),
        .model => try importModel(self, asset_rel, info, suggested_name, request.target, at),
        .sound => try importSound(self, asset_rel, suggested_name, request.target, at),
        .font, .hdri => null,
    };
}

/// A `.hdr` panorama (docs/ASSETS.md): with a place or a target — a drop
/// on the picture — it becomes the scene's SKY, through the same
/// `environment_ops.apply` the `set_environment` op runs, making the
/// `Environment` when the scene has none. A sky is the scene's, not an
/// entity's, so where it was dropped does not matter. Without either, the
/// file is only copied, and the warning says how to wear it.
fn importSky(
    self: *Session,
    allocator: Allocator,
    asset_rel: []const u8,
    info: import_mod.Info,
    request: api.ImportAssetRequest,
    warnings: *std.ArrayList([]const u8),
) api.Error!?Entity {
    if (info.width != info.height * 2) {
        try appendWarning(allocator, warnings, "{s} is {d}x{d}; a sky panorama is twice as wide as it is tall, so it will look stretched", .{ std.fs.path.basename(asset_rel), info.width, info.height });
    }
    if (request.target == null and request.place == null) {
        try appendWarning(allocator, warnings, "copied only: drop it on the picture, or set_environment {{\"environment\":{{\"sky\":\"hdri\",\"hdri\":\"{s}\"}}}}, to make it the sky", .{asset_rel});
        return null;
    }
    var request_buffer: [256]u8 = undefined;
    const json = std.fmt.bufPrint(&request_buffer, "{{\"environment\":{{\"sky\":\"hdri\",\"hdri\":{f}}}}}", .{std.json.fmt(asset_rel, .{})}) catch
        return opsFail("import_asset: the sky path is too long", asset_rel, error.InvalidField);
    const applied = try @import("environment_ops.zig").apply(self.allocator, &self.world, &self.registry, json);
    return applied.environment;
}

fn importTexture(
    self: *Session,
    asset_rel: []const u8,
    info: import_mod.Info,
    sheet: ?import_settings.SpriteSheet.Grid,
    suggested_name: []const u8,
    target: ?Entity,
    at: math.Vec,
    placed: bool,
) api.Error!?Entity {
    // On an entity: the picture becomes that surface's base colour. The
    // `Material` component is a no-op except for the map, so nothing else
    // about the entity changes.
    if (target) |entity| {
        var material = if (self.world.getComponent(entity, components.MaterialComponent)) |existing| existing.* else components.MaterialComponent{};
        material.setBaseColorTexture(asset_rel);
        self.world.setComponent(entity, components.MaterialComponent, material) catch return error.OutOfMemory;
        return entity;
    }
    if (!placed) return null;

    const aspect: f32 = if (info.height > 0) @as(f32, @floatFromInt(info.width)) / @as(f32, @floatFromInt(info.height)) else 1;
    const entity = self.world.createNamedEntity(suggested_name) catch return error.OutOfMemory;
    errdefer self.world.destroyEntity(entity);
    self.world.setComponent(entity, components.Transform, .{ .position = at }) catch return error.OutOfMemory;

    // A 2D project (an orthographic camera) wants a Sprite; a 3D one wants
    // a picture it can walk around, which is a textured plane.
    if (hasOrthographicCamera(self)) {
        var sprite = components.Sprite{};
        sprite.setTexture(asset_rel);
        sprite.size = .{ aspect, 1, 0, 0 };
        if (sheet) |grid| {
            sprite.frames = .{ @floatFromInt(grid.columns), @floatFromInt(grid.rows), 0, 0 };
            // A cell of a sheet is as wide as the cell, not as the sheet.
            const columns: f32 = @floatFromInt(grid.columns);
            const rows: f32 = @floatFromInt(grid.rows);
            sprite.size = .{ aspect * rows / columns, 1, 0, 0 };
        }
        self.world.setComponent(entity, components.Sprite, sprite) catch return error.OutOfMemory;
        // Face the camera, or a top-down scene gets an edge-on quad.
        self.world.setComponent(entity, components.Transform, .{
            .position = at,
            .rotation = cameraFacingRotation(self),
        }) catch return error.OutOfMemory;
    } else {
        var renderer = components.MeshRenderer{};
        renderer.setMesh("plane");
        renderer.setMaterial(asset_rel);
        self.world.setComponent(entity, components.MeshRenderer, renderer) catch return error.OutOfMemory;
        // The `plane` primitive is 10 m across; bring it to a metre. And
        // lift it by `decal_lift`: a drop point IS a surface, so a picture
        // laid exactly on it z-fights with the thing it was dropped onto
        // and reads as invisible (found on the first real drive).
        const shrink = 1.0 / world_plane_size;
        const transform = components.Transform{
            .position = math.vec3(at[0], at[1] + decal_lift, at[2]),
            .scale = math.vec3(aspect * shrink, 1, shrink),
        };
        self.world.setComponent(entity, components.Transform, transform) catch return error.OutOfMemory;
    }
    self.recordEvent(.spawn, entity, "{}");
    return entity;
}

fn importModel(
    self: *Session,
    asset_rel: []const u8,
    info: import_mod.Info,
    suggested_name: []const u8,
    target: ?Entity,
    at: math.Vec,
) api.Error!?Entity {
    const entity = if (target) |existing| existing else self.world.createNamedEntity(suggested_name) catch return error.OutOfMemory;
    var renderer = if (self.world.getComponent(entity, components.MeshRenderer)) |existing| existing.* else components.MeshRenderer{};
    renderer.setMesh(asset_rel);
    self.world.setComponent(entity, components.MeshRenderer, renderer) catch return error.OutOfMemory;

    // Stand it ON the point rather than centred through it: the drop point
    // is a surface, and a model whose origin is its middle would be half
    // buried.
    var transform = if (self.world.getComponent(entity, components.Transform)) |existing| existing.* else components.Transform{};
    if (target == null) {
        const lift = info.min[1] * info.unit_scale;
        transform.position = math.vec3(at[0], at[1] - lift, at[2]);
        if (info.unit_scale != 1) transform.scale = math.vec3(info.unit_scale, info.unit_scale, info.unit_scale);
        self.world.setComponent(entity, components.Transform, transform) catch return error.OutOfMemory;
        self.recordEvent(.spawn, entity, "{}");
    }
    return entity;
}

fn importSound(
    self: *Session,
    asset_rel: []const u8,
    suggested_name: []const u8,
    target: ?Entity,
    at: math.Vec,
) api.Error!?Entity {
    const entity = if (target) |existing| existing else self.world.createNamedEntity(suggested_name) catch return error.OutOfMemory;
    var source = if (self.world.getComponent(entity, components.AudioSource)) |existing| existing.* else components.AudioSource{};
    source.setClip(asset_rel);
    self.world.setComponent(entity, components.AudioSource, source) catch return error.OutOfMemory;
    if (target == null) {
        self.world.setComponent(entity, components.Transform, .{ .position = at }) catch return error.OutOfMemory;
        self.recordEvent(.spawn, entity, "{}");
    }
    return entity;
}

/// Whether the scene's active camera is orthographic — the one question
/// that decides "is this a 2D game" for the importer, and the same one the
/// preview's drop target asks to know whether a dropped picture becomes a
/// `Sprite` or a textured plane.
pub fn hasOrthographicCamera(self: *const Session) bool {
    const entity = self.activeCamera() orelse return false;
    const camera = self.world.getComponent(entity, components.CameraComponent) orelse return false;
    return camera.mode == .orthographic;
}

/// The rotation that makes a dropped `Sprite` face the active camera: the
/// camera's own.
///
/// A `Sprite` lies in its entity's local XY plane, so in a **top-down** 2D
/// scene — the camera at (0, 14, 0) looking straight down — an unrotated
/// one is edge-on and draws nothing at all. Wearing the camera's rotation
/// makes the quad parallel to the image plane whichever way the camera
/// looks, which is what "it appeared where I dropped it" means. (Found on
/// the first real drive: the sprite was in the scene file and nowhere on
/// the screen.) The camera's LOCAL rotation is used; a camera parented to
/// something rotated is a case the drop can get wrong and the person can
/// fix in one gizmo turn.
fn cameraFacingRotation(self: *const Session) math.Quat {
    const entity = self.activeCamera() orelse return math.qidentity;
    const transform = self.world.getComponent(entity, components.Transform) orelse return math.qidentity;
    return transform.rotation;
}

pub fn freeImportResult(allocator: Allocator, result: api.ImportResult) void {
    allocator.free(result.asset_path);
    allocator.free(result.entity_name);
    for (result.warnings) |line| allocator.free(line);
    allocator.free(result.warnings);
}

/// The `listAssets` op: `Session.ops()` calls it through the vtable.
pub fn opListAssets(ctx: *anyopaque, allocator: Allocator) api.Error![]api.AssetSummary {
    const self = from(ctx);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| self.allocator.free(name);
        names.deinit(self.allocator);
    }
    try asset_usage.listFiles(self.allocator, &self.project, asset_path_mod.assets_dir, "", &names);
    std.mem.sort([]u8, names.items, {}, lessThanPath);
    var scanned: std.heap.ArenaAllocator = .init(self.allocator);
    defer scanned.deinit();
    // Nothing brings back what is deleted by this list, so what a scene's
    // file says counts beside the scene as it is open.
    const open = try scene_file_ops.openScenes(self, scanned.allocator(), true);
    const uses = try asset_usage.usesOf(scanned.allocator(), &self.project, open, names.items);
    // Where each came from (`credits.json`); a broken one credits nothing
    // here and is `check`'s to report.
    var credit_diag = credits_mod.Diag{};
    var credits = credits_mod.read(self.allocator, &self.project, &credit_diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => credits_mod.Credits.init(self.allocator),
    };
    defer credits.deinit();

    var list: std.ArrayList(api.AssetSummary) = .empty;
    errdefer {
        for (list.items) |summary| freeAssetSummary(allocator, summary);
        list.deinit(allocator);
    }
    for (names.items, uses) |name, *use| {
        // A sidecar is reported as a property of its asset, never as one
        // (the import settings, a made file's recipe, a character's body, its
        // poses and the clips it borrows).
        if (import_settings.isSidecar(name) or sound_recipe.isRecipe(name) or skeleton_body.modelOf(name) != null or kept_clips.modelOf(name) != null) continue;
        const credit = credits.covering(name);
        const license = try allocator.dupe(u8, if (credit) |entry| entry.license else "");
        errdefer allocator.free(license);
        const author = try allocator.dupe(u8, if (credit) |entry| entry.author else "");
        errdefer allocator.free(author);
        const source = try allocator.dupe(u8, if (credit) |entry| entry.source else "");
        errdefer allocator.free(source);
        const owned = try allocator.dupe(u8, name);
        errdefer allocator.free(owned);
        const used_in = if (use.times == 0) "" else try std.fmt.allocPrint(allocator, "{f}", .{use.place});
        errdefer allocator.free(used_in);
        const sidecar = import_settings.sidecarPath(self.allocator, name) catch null;
        defer if (sidecar) |path| self.allocator.free(path);
        try list.append(allocator, .{
            .license = license,
            .author = author,
            .source = source,
            .path = owned,
            // A material file is authored, not imported, so `classify`
            // (which only knows what CAN be imported) does not name it.
            .kind = if (import_mod.classify(name)) |kind|
                assetKindOf(kind)
            else if (material_file_mod.isMaterialFile(name))
                .material
            else
                .other,
            .bytes = fileSize(self, name),
            .used_by = use.times,
            .may_be_used = use.mayBe(),
            .used_in = used_in,
            .has_settings = if (sidecar) |path| self.project.exists(path) else false,
            .made = hasRecipe(self, name),
        });
    }
    return list.toOwnedSlice(allocator);
}

fn lessThanPath(_: void, left: []u8, right: []u8) bool {
    return std.mem.lessThan(u8, left, right);
}

/// Whether `rel` has a recipe beside it: the engine made it
/// (`make_sound`, `make_music`) and can make it again.
fn hasRecipe(self: *const Session, rel: []const u8) bool {
    const path = sound_recipe.sidecarPath(self.allocator, rel) catch return false;
    defer self.allocator.free(path);
    return self.project.exists(path);
}

fn fileSize(self: *const Session, rel: []const u8) u64 {
    const absolute = self.project.resolve(self.allocator, rel) catch return 0;
    defer self.allocator.free(absolute);
    const stat = std.Io.Dir.cwd().statFile(self.io, absolute, .{}) catch return 0;
    return stat.size;
}

/// Free the result of `listAssets`.
pub fn freeAssetSummaries(allocator: Allocator, list: []const api.AssetSummary) void {
    for (list) |summary| freeAssetSummary(allocator, summary);
    allocator.free(list);
}

fn freeAssetSummary(allocator: Allocator, summary: api.AssetSummary) void {
    allocator.free(summary.path);
    allocator.free(summary.license);
    allocator.free(summary.author);
    allocator.free(summary.source);
    allocator.free(summary.used_in);
}

/// The `removeAsset` op: `Session.ops()` calls it through the vtable.
pub fn opRemoveAsset(ctx: *anyopaque, request: api.RemoveAssetRequest) api.Error!void {
    const self = from(ctx);
    var buffer: [asset_path_mod.max_path_len]u8 = undefined;
    const canonical = asset_path_mod.normalize(&buffer, request.path) orelse
        return opsFail("asset rm: not a valid asset path", request.path, error.InvalidField);
    if (asset_path_mod.escapesProject(canonical)) return opsFail("asset rm: path leaves the project", request.path, error.IoFailed);
    if (!self.project.exists(canonical)) return opsFail("asset rm: no such asset", canonical, error.NotFound);

    var scanned: std.heap.ArenaAllocator = .init(self.allocator);
    defer scanned.deinit();
    const arena = scanned.allocator();
    const open = try scene_file_ops.openScenes(self, arena, true);
    if (!request.force) {
        const use = (try asset_usage.usesOf(arena, &self.project, open, &.{canonical}))[0];
        if (use.times > 0) {
            ops_log.err("asset rm: {s} {s}; pass --force to delete it anyway", .{ canonical, try use.says(arena) });
            return error.InvalidField;
        }
    }
    // The sidecars go with it, or the next import of the same name
    // inherits settings nobody asked for (and a recipe would describe a
    // file that is not there).
    var beside: [5][]const u8 = undefined;
    for (&beside, [_][]const u8{ import_settings.suffix, sound_recipe.suffix, skeleton_body.suffix, pose_file.suffix, clip_file.suffix }) |*file, suffix| {
        file.* = try std.mem.concat(arena, u8, &.{ canonical, suffix });
    }
    const with = try asset_usage.goingWith(arena, &self.project, open, canonical, &beside);

    const absolute = try self.resolveInside(canonical);
    defer self.allocator.free(absolute);
    std.Io.Dir.cwd().deleteFile(self.io, absolute) catch |err| {
        return opsFail("asset rm: cannot delete", @errorName(err), error.IoFailed);
    };
    for (with) |path| {
        const sidecar = self.project.resolve(arena, path) catch continue;
        std.Io.Dir.cwd().deleteFile(self.io, sidecar) catch {};
    }
    if (self.renderer) |live| live.invalidateAsset(canonical);
    if (creditsWithout(self, canonical)) |without| {
        var credits = without;
        defer credits.deinit();
        credits_mod.write(self.allocator, &self.project, &credits) catch {};
    }
    ops_log.info("deleted {s}", .{canonical});
}

/// The project's credits without the file `path`'s own (a folder's stays for the
/// rest of it), to write once it is gone; null when it has none. The caller
/// `deinit`s them.
pub fn creditsWithout(self: *Session, path: []const u8) ?credits_mod.Credits {
    var diag = credits_mod.Diag{};
    var credits = credits_mod.read(self.allocator, &self.project, &diag) catch return null;
    if (credits.remove(path)) return credits;
    credits.deinit();
    return null;
}

test {
    _ = @import("asset_kit_ops_tests.zig");
    _ = @import("file_use_doors_tests.zig");
    _ = @import("packed_import_tests.zig");
}
