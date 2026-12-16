//! The `get_art_style` / `set_art_style` ops (docs/RENDERING.md → "Art
//! styles"): the whole game's look, picked by name.
//!
//! `set_art_style` is ONE change a person can undo. In order:
//!
//! 1. the project's prefab files (`prefabs/`, the least nested first) take the
//!    style, and the live instances are rebuilt from them — so a `Spawner`
//!    or a script that makes one at runtime makes it in the style too, and
//!    no instance carries the style as an override;
//! 2. the live world — every loaded scene — takes it (`project/art_styles.zig`:
//!    surfaces, outlines, every camera's `PostProcess`, sprite filters);
//! 3. every OTHER scene file under `scenes/` takes it on disk (a level the
//!    game loads later), through the prefab passes like every scene write;
//! 4. every material file a styled mesh wears takes the surface;
//! 5. `project.json` keeps the choice (`art_style`, which `spawn`,
//!    `instantiate` and a placed import read so what comes later wears it
//!    too) and the style's post stages in `rendering.post_process` (a level
//!    whose camera has no `PostProcess` draws the style from them);
//!
//! then ONE `edit:` checkpoint. The answer says what changed and the style's
//! hints. A package's prefabs are never written (their content is pinned by
//! hash): their instances carry the style as overrides instead.
//!
//! The CLI (`zigame style`), the MCP tools, the `/style` sheet's swatches and
//! the `/set_art_style` row are all one of these two calls.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const art_styles = @import("../project/art_styles.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const scene_files = @import("../project/scene_files.zig");
const material_file = @import("../assets/material_file.zig");
const components = @import("../components/mod.zig");
const serialization = @import("../scene/serialization.zig");
const prefab = @import("../scene/prefab.zig");
const scene_set = @import("../scene/scene_set.zig");
const world_mod = @import("../ecs/world.zig");
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;
const World = world_mod.World;
const Entity = world_mod.Entity;
const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;
const Material = components.MaterialComponent;

comptime {
    // Every post field a style owns is one the project fallback carries, or
    // the fallback could not draw the style in a level without a component.
    for (art_styles.post_fields) |name| {
        if (!@hasField(rendering_settings.PostProcess, name)) @compileError("rendering_settings.PostProcess lacks the style field " ++ name);
    }
}

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

fn fail(comptime what: []const u8, detail: []const u8, err: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return err;
}

/// A world write that went wrong midway: out of memory, or (never seen) an
/// entity the store refused — named in the log.
fn mapped(err: anyerror) api.Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return fail("set_art_style", @errorName(err), error.IoFailed);
}

/// The style `project.json` names now, or null. Read from the manifest the
/// project last adopted, so a hand edit counts as soon as hot reload takes it.
pub fn current(session: *const Session) ?art_styles.Style {
    return art_styles.fromManifestValue(session.project.manifest().art_style);
}

// ─── Material files ─────────────────────────────────────────────────────────

/// The project's material files, read on demand for the style's rules (an
/// unlit or custom-shader file is the person's own look, and a translucent
/// one takes no line).
fn fileLookup(session: *Session) art_styles.FileLookup {
    return .{ .context = session, .get = lookupFile };
}

fn lookupFile(context: *anyopaque, path: []const u8) ?Material {
    const session = from(context);
    const bytes = session.project.readFile(session.allocator, path, material_file.max_bytes) catch return null;
    defer session.allocator.free(bytes);
    var diag = material_file.Diag{};
    return material_file.parse(session.allocator, bytes, &diag) catch null;
}

/// Write `chosen`'s surface into the material file at `path`; true when the
/// file changed. A file that cannot be read or parsed is left alone (one
/// warning): `check` names it on its own.
fn restyleFile(session: *Session, path: []const u8, chosen: *const art_styles.Look) bool {
    var material = lookupFile(session, path) orelse {
        log.warn("{s}: not restyled (unreadable, or not a material file)", .{path});
        return false;
    };
    if (material.unlit or material.shader_len > 0) return false;
    if (!art_styles.styleMaterial(&material, chosen)) return false;
    const encoded = material_file.encode(session.allocator, material) catch return false;
    defer session.allocator.free(encoded);
    expectOwnWrite(session, path);
    session.project.writeFile(path, encoded) catch |err| {
        log.warn("{s}: not restyled ({s})", .{ path, @errorName(err) });
        return false;
    };
    confirmOwnWrite(session, path);
    if (session.renderer) |live| live.invalidateAsset(path);
    return true;
}

/// Our own writes are not edits on disk to hot-reload.
fn expectOwnWrite(session: *Session, rel: []const u8) void {
    const watcher = session.watcher orelse return;
    watcher.expectWrite(rel) catch {};
}

fn confirmOwnWrite(session: *Session, rel: []const u8) void {
    const watcher = session.watcher orelse return;
    watcher.confirmWrite(rel) catch {};
}

// ─── get_art_style ───────────────────────────────────────────────────────────

/// `get_art_style`: the style the project wears and every style the engine
/// draws, with what each writes and its hints. Caller frees.
pub fn opGetArtStyle(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
    return art_styles.describe(allocator, current(from(ctx)));
}

// ─── set_art_style ───────────────────────────────────────────────────────────

/// Everything one `set_art_style` changed, for the answer.
const Changes = struct {
    /// The live world, every other scene and every prefab, counted together.
    world: art_styles.Report = .{},
    /// Prefab files written (project-relative).
    prefabs: std.ArrayList([]u8) = .empty,
    /// Scene files written that were not loaded.
    scenes: std.ArrayList([]u8) = .empty,
    /// Material files written.
    material_files: std.ArrayList([]u8) = .empty,
    /// Files that could not be read, so were left as they are.
    unreadable: std.ArrayList([]u8) = .empty,
    project_json: bool = false,

    fn deinit(self: *Changes, allocator: Allocator) void {
        self.world.deinit(allocator);
        inline for (.{ &self.prefabs, &self.scenes, &self.material_files, &self.unreadable }) |list| {
            for (list.items) |path| allocator.free(path);
            list.deinit(allocator);
        }
    }

    fn note(allocator: Allocator, list: *std.ArrayList([]u8), path: []const u8) Allocator.Error!void {
        const owned = try allocator.dupe(u8, path);
        errdefer allocator.free(owned);
        try list.append(allocator, owned);
    }

    fn any(self: *const Changes) bool {
        return self.world.changedWorld() or self.prefabs.items.len + self.scenes.items.len + self.material_files.items.len > 0 or self.project_json;
    }
};

/// `set_art_style`: see the file comment. Caller frees the answer.
pub fn opSetArtStyle(ctx: *anyopaque, allocator: Allocator, request: api.SetArtStyleRequest) api.Error![]u8 {
    const session = from(ctx);
    const choice = art_styles.Choice.parse(request.style) orelse
        return fail("set_art_style: no style called that (" ++ art_styles.choice_list ++ ")", request.style, error.InvalidField);
    if (session.play_state != .stopped) return fail("set_art_style", "the game is playing; stop it first (a style is written into the scenes and project.json)", error.PlayInProgress);
    const chosen = art_styles.look(choice);
    const previous = current(session);

    var changes = Changes{};
    defer changes.deinit(session.allocator);
    const files = fileLookup(session);
    restylePrefabFiles(session, choice, files, &changes) catch |err| return mapped(err);
    art_styles.applyToWorld(session.allocator, &session.world, choice, files, &changes.world) catch |err| return mapped(err);
    restyleSceneFiles(session, choice, files, &changes) catch |err| return mapped(err);
    for (changes.world.files.items) |path| {
        if (restyleFile(session, path, chosen)) try Changes.note(session.allocator, &changes.material_files, path);
    }
    changes.project_json = try writeProjectSetting(session, choice);

    // ONE checkpoint for all of it: the loaded scenes are saved by it.
    const caption = std.fmt.allocPrint(allocator, "Art style: {s}", .{chosen.label}) catch return error.OutOfMemory;
    defer allocator.free(caption);
    var commit: []const u8 = "";
    var files_changed: u32 = 0;
    var checkpoint_error: ?api.Error = null;
    if (session.ops().checkpoint(allocator, .{ .summary = caption, .kind = .direct_edit })) |done| {
        commit = done.commit;
        files_changed = done.files_changed;
    } else |err| {
        // The scenes and the files hold the style; only the commit is
        // missing (a project without git). Said, not thrown.
        checkpoint_error = err;
        log.warn("set_art_style: no checkpoint ({s}); the style is applied", .{@errorName(err)});
    }
    defer if (commit.len > 0) allocator.free(commit);
    const counts = &changes.world;
    log.info("art style {s}: {d} surfaces, {d} outlines, {d} cameras, {d} prefabs, {d} other scenes, {d} material files", .{
        choice.name(),
        counts.surfaces_set + counts.surfaces_added + counts.surfaces_removed,
        counts.outlines_set + counts.outlines_added + counts.outlines_removed,
        counts.cameras_set + counts.cameras_added + counts.cameras_removed,
        changes.prefabs.items.len,
        changes.scenes.items.len,
        changes.material_files.items.len,
    });

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var jws: Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    writeAnswer(&jws, choice, previous, chosen, &changes, commit, files_changed, checkpoint_error) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// Whether `rel` is one of the scenes the live world holds (the open one,
/// or one loaded under it): those take the style in memory.
fn isLoaded(session: *const Session, rel: []const u8) bool {
    if (session.scene_path) |open| {
        if (scene_set.samePath(open, rel)) return true;
    }
    for (session.scene_set.slice()) |*loaded| {
        if (scene_set.samePath(loaded.getPath(), rel)) return true;
    }
    return false;
}

/// Load `rel` into `world` through `library` (its instances expanded); false
/// when it cannot be read or parsed (noted in `changes.unreadable`).
fn loadFile(session: *Session, library: *prefab.Library, rel: []const u8, world: *World, changes: *Changes) Allocator.Error!bool {
    const bytes = session.project.readFile(session.allocator, rel, serialization.max_scene_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try Changes.note(session.allocator, &changes.unreadable, rel);
            return false;
        },
    };
    defer session.allocator.free(bytes);
    var diag = serialization.Diag{};
    prefab.loadText(library, world, bytes, &diag, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.warn("set_art_style: {s} not restyled ({s})", .{ rel, if (diag.message().len > 0) diag.message() else @errorName(err) });
            try Changes.note(session.allocator, &changes.unreadable, rel);
            return false;
        },
    };
    return true;
}

/// Style the file `rel` on disk; true when it changed and was written. The
/// world's counts and the material files it wears join `changes.world`.
fn restyleFileOnDisk(session: *Session, rel: []const u8, choice: art_styles.Choice, files: art_styles.FileLookup, changes: *Changes) !bool {
    const allocator = session.allocator;
    // Against the prefab texts on disk NOW: a prefab restyled a moment ago
    // already carries the style, so its instances here change nothing.
    var library = scene_files.projectLibrary(allocator, &session.project, &session.registry);
    defer library.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    if (!try loadFile(session, &library, rel, &world, changes)) return false;
    var report = art_styles.Report{};
    defer report.deinit(allocator);
    try art_styles.applyToWorld(allocator, &world, choice, files, &report);
    try changes.world.merge(allocator, &report);
    if (!report.changedWorld()) return false;
    const json = try prefab.writeDocument(allocator, &library, &world, null);
    defer allocator.free(json);
    expectOwnWrite(session, rel);
    session.project.writeFile(rel, json) catch |err| {
        log.warn("set_art_style: {s} not written ({s})", .{ rel, @errorName(err) });
        return false;
    };
    confirmOwnWrite(session, rel);
    return true;
}

/// How deep a prefab file nests others; 0 when it does not load.
fn nesting(session: *Session, rel: []const u8) usize {
    var library = scene_files.projectLibrary(session.allocator, &session.project, &session.registry);
    defer library.deinit();
    var diag = serialization.Diag{};
    const built = library.base(rel, &diag) catch return 0;
    return built.sources.len;
}

const Pending = struct { path: []const u8, depth: usize };

fn shallowerFirst(_: void, left: Pending, right: Pending) bool {
    if (left.depth != right.depth) return left.depth < right.depth;
    return std.mem.lessThan(u8, left.path, right.path);
}

/// Step 1: the project's `prefabs/`, least nested first, then the live
/// instances rebuilt from what was written.
fn restylePrefabFiles(session: *Session, choice: art_styles.Choice, files: art_styles.FileLookup, changes: *Changes) !void {
    const allocator = session.allocator;
    const all = try scene_files.allSceneFiles(allocator, &session.project);
    defer scene_files.freeList(allocator, all);
    var pending: std.ArrayList(Pending) = .empty;
    defer pending.deinit(allocator);
    for (all) |rel| {
        if (!std.mem.startsWith(u8, rel, prefab.folder ++ "/")) continue;
        try pending.append(allocator, .{ .path = rel, .depth = nesting(session, rel) });
    }
    std.mem.sort(Pending, pending.items, {}, shallowerFirst);
    for (pending.items) |item| {
        if (try restyleFileOnDisk(session, item.path, choice, files, changes)) try Changes.note(allocator, &changes.prefabs, item.path);
    }
    // The live instances follow their files now, so the save the checkpoint
    // makes finds nothing to write as an override.
    for (changes.prefabs.items) |rel| session.onPrefabChanged(rel, .modified);
}

/// Step 3: every scene file under `scenes/` the live world does not hold.
fn restyleSceneFiles(session: *Session, choice: art_styles.Choice, files: art_styles.FileLookup, changes: *Changes) !void {
    const allocator = session.allocator;
    const all = try scene_files.allSceneFiles(allocator, &session.project);
    defer scene_files.freeList(allocator, all);
    for (all) |rel| {
        if (!std.mem.startsWith(u8, rel, "scenes/") or isLoaded(session, rel)) continue;
        if (try restyleFileOnDisk(session, rel, choice, files, changes)) try Changes.note(allocator, &changes.scenes, rel);
    }
}

fn writeAnswer(
    jws: *Stringify,
    choice: art_styles.Choice,
    previous: ?art_styles.Style,
    chosen: *const art_styles.Look,
    changes: *const Changes,
    commit: []const u8,
    files_changed: u32,
    checkpoint_error: ?api.Error,
) Stringify.Error!void {
    const report = &changes.world;
    try jws.beginObject();
    try jws.objectField("style");
    try jws.write(choice.name());
    try jws.objectField("label");
    try jws.write(chosen.label);
    try jws.objectField("previous");
    if (previous) |style| try jws.write(@tagName(style)) else try jws.write(null);
    try jws.objectField("changed");
    try jws.write(changes.any());
    try jws.objectField("surfaces");
    try writeCounts(jws, report.surfaces_set, report.surfaces_added, report.surfaces_removed);
    try jws.objectField("kept");
    try jws.write(report.kept);
    try jws.objectField("outlines");
    try writeCounts(jws, report.outlines_set, report.outlines_added, report.outlines_removed);
    try jws.objectField("cameras");
    try writeCounts(jws, report.cameras_set, report.cameras_added, report.cameras_removed);
    try jws.objectField("sprites");
    try jws.write(report.sprites_set);
    try jws.objectField("prefabs");
    try jws.write(changes.prefabs.items);
    try jws.objectField("other_scenes");
    try jws.write(changes.scenes.items);
    try jws.objectField("material_files");
    try jws.write(changes.material_files.items);
    if (changes.unreadable.items.len > 0) {
        try jws.objectField("not_restyled");
        try jws.write(changes.unreadable.items);
    }
    try jws.objectField("project_json");
    try jws.write(changes.project_json);
    try jws.objectField("checkpoint");
    if (commit.len > 0) {
        try jws.beginObject();
        try jws.objectField("commit");
        try jws.write(commit[0..@min(commit.len, 7)]);
        try jws.objectField("files");
        try jws.write(files_changed);
        try jws.endObject();
    } else try jws.write(null);
    if (checkpoint_error) |err| {
        try jws.objectField("checkpoint_error");
        try jws.write(@errorName(err));
    }
    try jws.objectField("hints");
    try jws.write(chosen.hints);
    try jws.endObject();
}

fn writeCounts(jws: *Stringify, set: u32, added: u32, removed: u32) Stringify.Error!void {
    try jws.beginObject();
    try jws.objectField("set");
    try jws.write(set);
    try jws.objectField("added");
    try jws.write(added);
    try jws.objectField("removed");
    try jws.write(removed);
    try jws.endObject();
}

// ─── project.json ────────────────────────────────────────────────────────────

/// `project.json`: `art_style` names the choice and `rendering.post_process`
/// carries the style's post fields, in one write. `none` takes both away
/// again — the fallback entirely when it held nothing but a style's fields.
/// True when the file changed.
fn writeProjectSetting(session: *Session, choice: art_styles.Choice) api.Error!bool {
    const patch = projectPatch(session.allocator, session.project.manifest_text, choice) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail("set_art_style", "project.json is not a JSON object", error.InvalidField),
    };
    defer session.allocator.free(patch);
    const candidate = session.project.manifestWithPatch(session.allocator, patch) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail("set_art_style", "project.json could not take the style", error.IoFailed),
    };
    defer session.allocator.free(candidate);
    if (std.mem.eql(u8, candidate, session.project.manifest_text)) return false;
    session.project.replaceManifest(candidate) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest => fail("set_art_style", "the style's rendering values were refused by project.json's checks", error.InvalidField),
        else => fail("set_art_style", "project.json not written", error.IoFailed),
    };
    return true;
}

/// The merge patch `writeProjectSetting` applies to `manifest` (pure, for
/// tests): objects merge, `null` removes a key. Caller frees.
pub fn projectPatch(allocator: Allocator, manifest: []const u8, choice: art_styles.Choice) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var jws: Stringify = .{ .writer = &out.writer };
    try jws.beginObject();
    try jws.objectField(art_styles.manifest_key);
    switch (choice) {
        .none => try jws.write(null),
        .style => |style| {
            try jws.beginObject();
            try jws.objectField("style");
            try jws.write(@tagName(style));
            try jws.endObject();
        },
    }
    switch (choice) {
        .style => {
            try jws.objectField("rendering");
            try jws.beginObject();
            try jws.objectField("post_process");
            try jws.beginObject();
            const post = &art_styles.look(choice).post;
            inline for (art_styles.post_fields) |name| {
                try jws.objectField(name);
                try art_styles.writeValue(&jws, @field(post.*, name));
            }
            try jws.endObject();
            try jws.endObject();
        },
        .none => try writeClearedRendering(allocator, &jws, manifest),
    }
    try jws.endObject();
    return out.toOwnedSlice();
}

/// `none`'s half of the patch: every owned field of the fallback taken out,
/// the fallback with them when nothing else is left in it, and `rendering`
/// too when the fallback was all it held. Nothing when there is no fallback.
fn writeClearedRendering(allocator: Allocator, jws: *Stringify, manifest: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, manifest, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidManifest;
    const rendering = parsed.value.object.get("rendering") orelse return;
    if (rendering != .object) return;
    const post = rendering.object.get("post_process") orelse return;
    if (post != .object) return;
    var foreign = false;
    var keys = post.object.iterator();
    while (keys.next()) |entry| {
        if (!isOwnedPost(entry.key_ptr.*)) foreign = true;
    }
    try jws.objectField("rendering");
    if (!foreign and rendering.object.count() == 1) return jws.write(null);
    try jws.beginObject();
    try jws.objectField("post_process");
    if (!foreign) {
        try jws.write(null);
    } else {
        try jws.beginObject();
        for (art_styles.post_fields) |name| {
            if (post.object.get(name) == null) continue;
            try jws.objectField(name);
            try jws.write(null);
        }
        try jws.endObject();
    }
    try jws.endObject();
}

fn isOwnedPost(name: []const u8) bool {
    for (art_styles.post_fields) |owned| {
        if (std.mem.eql(u8, owned, name)) return true;
    }
    return false;
}

// ─── New entities follow the style ──────────────────────────────────────────

/// **A new entity in a styled project** — `spawn`, `instantiate` and a placed
/// import call this after making it. `named` is the spawn request's
/// components object: a `Material` or `Outline` it names is put back over
/// the style's, so what the caller asked for wins and the style fills the
/// rest. Does nothing in a project without a style. Never fails the caller's
/// op: a problem is a log line.
pub fn styleNew(session: *Session, entity: Entity, named: ?std.json.ObjectMap) void {
    const style = current(session) orelse return;
    const chosen = art_styles.look(.{ .style = style });
    var stack: [64]Entity = undefined;
    var count: usize = 1;
    stack[0] = entity;
    // The entity and everything under it (an instance's members, a model's
    // children), each as the style dresses a new one.
    while (count > 0) {
        count -= 1;
        const next = stack[count];
        const file = art_styles.styleNewEntity(&session.world, next, chosen, fileLookup(session)) catch |err| {
            log.warn("entity {d}: not dressed in the {s} style ({s})", .{ next, @tagName(style), @errorName(err) });
            return;
        };
        if (file) |path| _ = restyleFile(session, path, chosen);
        for (session.world.getChildren(next) orelse &.{}) |child| {
            if (count == stack.len) break;
            stack[count] = child;
            count += 1;
        }
    }
    const object = named orelse return;
    inline for (.{ &components.material_meta, &components.outline_meta }) |meta| {
        if (object.get(meta.name)) |value| {
            if (session.world.getComponentByMetaMut(entity, meta)) |ptr| {
                var diag = serialization.Diag{};
                serialization.applyComponentJsonDiag(meta, ptr, value, &diag) catch {};
            }
        }
    }
}

test {
    _ = @import("art_style_ops_tests.zig");
}
