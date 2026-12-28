//! **Who uses a file of the project** (docs/ASSETS.md → "Where-used"): the one
//! answer that `/assets` → Delete unused, `zigame asset rm` and `remove_file`
//! go by. One pass over the files that can name a path — the JSON of the
//! scenes, prefabs, screens, cues, time lines, conversations and snapshots, of the game's own tables, of
//! its lines in every language, of the packages and of `assets/` itself
//! (materials, state graphs, movesets), `project.json`, the Lua and the native
//! code — producing who names each file, how often and where.
//!
//! The JSON walk is **generic**: it compares every string value, so it finds
//! `MeshRenderer.mesh`, `MeshRenderer.material`, every texture of a `Material`
//! and of a `SurfaceWear`, `Sprite.texture`, `Tilemap.tileset`, `Tilemap.map`,
//! `AudioSource.clip` and any component added after this file was written, with
//! no list of field names to keep in step. Code is scanned as text instead — a
//! script that mentions the path in a string counts as a user, which is the
//! answer that keeps `zigame asset rm` from deleting a sound the game plays —
//! and so is JSON that does not parse. A name put together from parts counts
//! for every file it can be (`built_names.zig`): each of those "may be used".
//!
//! So does a name that the engine completes (`completed_names.zig`). And a
//! `.blend` uses the model it is exported to, for its next save brings that
//! back. `usesOf` looks for the rest in every other file of the project, and
//! keeps a licence as long as a file is there that it can be about.
//!
//! Core layer: `project/` and `std.json` only.
const std = @import("std");
const project_mod = @import("../project/project.zig");
const art = @import("../blender/art.zig");
const asset_path = @import("asset_path.zig");
const built_names = @import("built_names.zig");
const completed_names = @import("completed_names.zig");
const import_mod = @import("import.zig");
const import_settings = @import("import_settings.zig");
const sound_recipe = @import("../sound_design/recipe.zig");
const manifest_mod = @import("../project/manifest.zig");
const gltf = @import("gltf.zig");
const clip_file = @import("../animation/clip_file.zig");
const pose_file = @import("../animation/pose_file.zig");
const skeleton_body = @import("../physics/skeleton_body.zig");
const cue_file = @import("../cues/cue_file.zig");
const blocking_io = @import("../util/blocking_io.zig");
const folder_walk = @import("../util/folder_walk.zig");
const mentions = @import("../project/mentions.zig");
const strings_mod = @import("../ui/strings.zig");
const languages = @import("../ui/languages.zig");

const Allocator = std.mem.Allocator;

/// Directory scene files live in.
pub const scenes_dir = "scenes";
/// Directory prefab files live in (docs/PROJECT_FORMAT.md → "Prefabs").
pub const prefabs_dir = "prefabs";
/// Directory reusable material files live in (docs/ASSETS.md → "Materials as files").
pub const materials_dir = "assets/materials";
/// Directories its time lines and its conversations live in (docs/STORY.md).
const timelines_dir = "timelines";
const talks_dir = "talks";
const quests_dir = "quests";
/// Directory Lua behaviour lives in.
pub const scripts_dir = "scripts";
/// Directory effect files live in (docs/EFFECTS.md).
pub const effects_dir = "effects";

/// Where JSON that names assets is, `assets/` itself among them: a material, a
/// state graph and a moveset are files there. An effect names its pictures, its
/// sounds and the models it throws.
const json_dirs = [_][]const u8{ scenes_dir, prefabs_dir, effects_dir, "ui", cue_file.folder, timelines_dir, talks_dir, quests_dir, asset_path.assets_dir, "data", "snapshots", "packages" };

/// Where code is that is no Lua, and what it ends in.
const code_dirs = [_]struct { []const u8, []const u8 }{ .{ "src", ".zig" }, .{ "tools", ".py" }, .{ art.folder, ".py" } };

/// Largest text file the scan reads: the largest scene that can be opened
/// (`serialization.max_scene_bytes`).
pub const max_scan_bytes: usize = 64 * 1024 * 1024;

/// A scene that is open, as it is now.
pub const Open = mentions.Open;

/// Where a file is named.
pub const Place = struct {
    /// Project-relative; the index's own.
    file: []const u8 = "",
    /// From 1 on. 0 in a file that has no lines, a model.
    line: u32 = 0,
    /// Whose it is there: an entity, a setting of `project.json`. Or "".
    of: []const u8 = "",
    how: Use.How = .named,

    pub fn format(self: Place, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll(self.file);
        if (self.line != 0) try writer.print(":{d}", .{self.line});
    }
};

/// Who uses a file.
pub const Use = struct {
    /// How often it is named, for certain or maybe, and how often for certain.
    times: u32 = 0,
    named: u32 = 0,
    how: How = .nobody,
    /// The first place that says so, a certain one before a maybe.
    place: Place = .{},
    /// All of them, file by file (`usesOf`).
    places: []const Place = &.{},

    pub const How = enum {
        nobody,
        named,
        /// That one is exported to it, and its next save would bring it back.
        made,
        /// It has the settings of that one, or what it was made from.
        describes,
        /// A name is put together there that can be this file's.
        fits,
        /// Its name is there without its folder, or where the engine reads no
        /// names.
        mentioned,
        /// That file could not be read, and may name it.
        unread,
        /// It is a licence or a note, and that file is there with it.
        beside,
        /// It is what a model is made from, and no file says so.
        source,

        fn isMaybe(self: How) bool {
            return switch (self) {
                .nobody, .named, .made, .describes, .beside, .source => false,
                .fits, .mentioned, .unread => true,
            };
        }
    };

    pub fn mayBe(self: *const Use) bool {
        return self.how.isMaybe();
    }

    /// Whether somebody names it, for certain.
    fn isNamed(self: *const Use) bool {
        return self.named > 0;
    }

    /// Nobody but the one at `place` uses it.
    fn only(arena: Allocator, place: Place) error{OutOfMemory}!Use {
        return .{ .times = 1, .named = @intFromBool(!place.how.isMaybe()), .how = place.how, .place = place, .places = try arena.dupe(Place, &.{place}) };
    }

    fn add(self: *Use, place: Place) void {
        const certain = !place.how.isMaybe();
        if (self.times == 0 or (certain and self.mayBe())) {
            self.how = place.how;
            self.place = place;
        }
        self.times += 1;
        self.named += @intFromBool(certain);
    }

    /// What is said of it after its name: "is used: scenes/main.json:12 names
    /// it".
    pub fn says(self: *const Use, arena: Allocator) error{OutOfMemory}![]const u8 {
        const print = std.fmt.allocPrint;
        return switch (self.how) {
            .nobody => "is not used",
            .named => if (self.named == 1)
                print(arena, "is used: {f} names it", .{self.place})
            else
                print(arena, "is used {d} times, first in {f}", .{ self.named, self.place }),
            .made => print(arena, "is used: {f} is exported to it", .{self.place}),
            .describes => print(arena, "is used: it belongs to {f}", .{self.place}),
            .fits => print(arena, "may be used: {f} puts a name together that fits it", .{self.place}),
            .mentioned => print(arena, "may be used: {f} has its name", .{self.place}),
            .unread => print(arena, "may be used: {f} could not be read", .{self.place}),
            .beside => print(arena, "goes with {f}", .{self.place}),
            .source => "is a Blender file, which a model can be made from",
        };
    }

    /// A line for each file that uses it, in words a person can check:
    /// `scenes/main.json (Fox, Cap and 2 more)`, `scripts/game.lua:12, 40`.
    pub fn lines(self: *const Use, arena: Allocator) error{OutOfMemory}![]const []const u8 {
        var said: std.ArrayList([]const u8) = .empty;
        var from: usize = 0;
        while (from < self.places.len) {
            const file = self.places[from].file;
            var until = from + 1;
            while (until < self.places.len and std.mem.eql(u8, self.places[until].file, file)) until += 1;
            try said.append(arena, try lineOf(arena, self.places[from..until]));
            from = until;
        }
        return said.items;
    }
};

/// Places told of one file before the rest is a number.
const most_told = 3;

/// What is said of the places of one file.
fn lineOf(arena: Allocator, places: []const Place) error{OutOfMemory}![]const u8 {
    const print = std.fmt.allocPrint;
    const first = &places[0];
    switch (first.how) {
        .made => return print(arena, "{s} (which exports to it)", .{first.file}),
        .describes => return print(arena, "{s} (these are its settings)", .{first.file}),
        .mentioned => return print(arena, "{f} (has its name)", .{first.*}),
        .unread => return print(arena, "{f} (could not be read)", .{first.*}),
        .beside => return print(arena, "{s} (which it goes with)", .{first.file}),
        .nobody, .named, .fits, .source => {},
    }
    // By what a person calls them, where they have a name, else by the line.
    const have_names = first.of.len != 0;
    var told: std.ArrayList([]const u8) = .empty;
    var more: usize = 0;
    var maybe = true;
    each: for (places) |*place| {
        maybe = maybe and place.how.isMaybe();
        if (have_names != (place.of.len != 0)) continue;
        const word = if (have_names) place.of else if (place.line == 0) continue else try print(arena, "{d}", .{place.line});
        for (told.items) |known| if (std.mem.eql(u8, known, word)) continue :each;
        if (told.items.len < most_told) try told.append(arena, word) else more += 1;
    }
    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(arena, first.file);
    if (told.items.len != 0) {
        try line.print(arena, "{s}{s}", .{ if (have_names) " (" else ":", try std.mem.join(arena, ", ", told.items) });
        if (more != 0) try line.print(arena, " and {d} more", .{more});
        if (have_names) try line.append(arena, ')');
    }
    if (maybe) try line.appendSlice(arena, " (a name put together there fits it)");
    return line.items;
}

/// Whether `file` only says something about `path` and goes where it goes: its
/// import settings, the recipe it was made from, where a `.blend` exports to, the
/// body, creature checks, kept poses and borrowed clips of a skinned model.
pub fn describes(file: []const u8, path: []const u8) bool {
    return std.ascii.eqlIgnoreCase(describedBy(file) orelse return false, path);
}

/// The file that `file` says something about, whether there is one or not.
fn describedBy(file: []const u8) ?[]const u8 {
    for ([_][]const u8{ import_settings.suffix, sound_recipe.suffix, art.sidecar_suffix, @import("../creature/places.zig").suffix }) |suffix| {
        if (file.len > suffix.len and std.mem.endsWith(u8, file, suffix)) return file[0 .. file.len - suffix.len];
    }
    return skeleton_body.modelOf(file) orelse pose_file.modelOf(file) orelse clip_file.modelOf(file);
}

/// Those of `files` that go with `path` when it is taken out: they say something
/// about it (`describes`), and nothing names them. Another character may fall
/// with this one's body.
pub fn goingWith(arena: Allocator, project: *const project_mod.Project, open: []const Open, path: []const u8, files: []const []const u8) error{OutOfMemory}![]const []const u8 {
    var with: std.ArrayList([]const u8) = .empty;
    var asked: ?ReferenceIndex = null;
    for (files) |file| {
        if (!describes(file, path) or !project.exists(file)) continue;
        if (skeleton_body.modelOf(file) != null) {
            if (asked == null) asked = try ReferenceIndex.buildWith(arena, project, open);
            if (asked.?.useOf(file).isNamed()) continue;
        }
        try with.append(arena, file);
    }
    return with.items;
}

/// **Who uses each of `paths`**, files of the project as it spells them, for
/// whoever would take one out. What the files the engine reads do not name is
/// looked for in all the others too, by its whole name
/// (`project/mentions.zig`): a table in columns, a key, a text in a form of its
/// own. `open` are the scenes that are open (`scene_file_ops.openScenes`).
pub fn usesOf(arena: Allocator, project: *const project_mod.Project, open: []const Open, paths: []const []const u8) error{OutOfMemory}![]const Use {
    const index: ReferenceIndex = try .buildWith(arena, project, open);
    return index.usesOf(arena, project, open, paths);
}

/// `usesOf` for one file, with every place that names it (`Use.places`).
pub fn useOf(arena: Allocator, project: *const project_mod.Project, open: []const Open, path: []const u8) error{OutOfMemory}!Use {
    const index: ReferenceIndex = try .buildWith(arena, project, open);
    var found = (try index.usesOf(arena, project, open, &.{path}))[0];
    if (found.places.len == 0) found.places = try index.placesOf(arena, path);
    return found;
}

/// Whether a file says who made the others in its folder, or on which terms
/// they are passed on. Nothing names it, and a copy without it is no licensed
/// one: `OFL.txt` is with every font zigame puts into a project.
fn isLicence(path: []const u8) bool {
    const name = std.fs.path.basenamePosix(path);
    if (import_mod.classify(name) != null or describedBy(name) != null) return false;
    var words = std.mem.tokenizeAny(u8, name, " ._-()");
    while (words.next()) |word| {
        for ([_][]const u8{
            "license", "licence", "licenses", "licences", "ofl",         "ufl",
            "copying", "notice",  "notices",  "credits",  "attribution", "copyright",
            "readme",
        }) |known| if (std.ascii.eqlIgnoreCase(word, known)) return true;
    }
    return false;
}

/// The first file, by name, that a licence can be about: one in its folder or
/// below. Null when it is alone there.
fn fileBeside(arena: Allocator, project: *const project_mod.Project, licence: []const u8) error{OutOfMemory}!?[]const u8 {
    var names: std.ArrayList([]u8) = .empty;
    try listFiles(arena, project, std.fs.path.dirnamePosix(licence) orelse return null, "", &names);
    var first: ?[]const u8 = null;
    for (names.items) |name| {
        if (isLicence(name) or describedBy(name) != null) continue;
        if (first == null or std.mem.lessThan(u8, name, first.?)) first = name;
    }
    return first;
}

/// What the project's own files name, and where.
pub const ReferenceIndex = struct {
    /// All it holds is this one's.
    arena: std.heap.ArenaAllocator,
    /// By canonical asset path.
    whole: Table = .empty,
    /// The names the engine completes, by the path they become, in small
    /// letters.
    completed: Table = .empty,
    /// The names the game puts together itself, as patterns.
    built: Table = .empty,
    /// Each time a file is named, in the order the files were read.
    notes: std.ArrayList(Note) = .empty,
    /// The notes before this one are the open scenes', while their files are
    /// read too: what is said there again is no other use.
    known: usize = 0,

    const Table = std.StringArrayHashMapUnmanaged(Named);
    /// The first and the last note of a name.
    const Named = struct { first: u32, last: u32 };
    /// A place, and the next note of the same name.
    const Note = struct { place: Place, next: u32 = no_note };
    const no_note = std.math.maxInt(u32);

    /// Scan the project. A file that cannot be read or parsed simply
    /// contributes nothing: an index is an answer about what IS referenced,
    /// never a validator (that is `zigame check`).
    pub fn build(allocator: Allocator, project: *const project_mod.Project) error{OutOfMemory}!ReferenceIndex {
        return buildWith(allocator, project, &.{});
    }

    /// `build`, with the scenes that are open as they are now.
    fn buildWith(allocator: Allocator, project: *const project_mod.Project, open: []const Open) error{OutOfMemory}!ReferenceIndex {
        var index = ReferenceIndex{ .arena = .init(allocator) };
        errdefer index.deinit();
        for (open) |*scene| try index.scanOpen(scene);
        index.known = index.notes.items.len;
        for (open) |*scene| if (scene.saved_too and scene.path.len != 0) try index.scanFile(project, try index.arena.allocator().dupe(u8, scene.path));
        index.known = 0;
        // An asset only a prefab, a screen, a cue or a table uses is still in use.
        for (json_dirs) |dir| try index.scanDir(project, open, dir, ".json");
        try index.scanFile(project, manifest_mod.file_name);
        try index.scanStrings(project);
        try index.scanScripts(project);
        for (code_dirs) |code| try index.scanDir(project, open, code[0], code[1]);
        // A model's own buffers and textures are used by the model: a kit's
        // `Textures/colormap.png` is named by every GLB of the kit and by no
        // scene, and called unused it would be the first thing deleted.
        try index.scanModels(project);
        try index.scanSources(project);
        return index;
    }

    pub fn deinit(self: *ReferenceIndex) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// How many times the asset `path` is named (any spelling: the `assets/`
    /// prefix may be missing, separators may be back slashes).
    pub fn get(self: *const ReferenceIndex, path: []const u8) u32 {
        return self.use(path).times;
    }

    /// Who names it, in any spelling too.
    pub fn use(self: *const ReferenceIndex, path: []const u8) Use {
        var buffer: [asset_path.max_path_len]u8 = undefined;
        return self.useOf(asset_path.normalize(&buffer, path) orelse return .{});
    }

    /// Who names the file `path`, spelled as the project spells it.
    fn useOf(self: *const ReferenceIndex, path: []const u8) Use {
        var found: Use = .{};
        var users: Users = .{ .index = self, .path = path };
        while (users.next()) |note| found.add(self.notes.items[note].place);
        return found;
    }

    /// What the game says, `strings.json` and a file beside it for each other
    /// language: a line of theirs can have a picture in it, `[icon=art/coin.png]`
    /// (docs/UI.md → "Rich text").
    fn scanStrings(self: *ReferenceIndex, project: *const project_mod.Project) error{OutOfMemory}!void {
        const io = blocking_io.io();
        var dir = std.Io.Dir.cwd().openDir(io, project.root, .{ .iterate = true }) catch return;
        defer dir.close(io);
        var files = dir.iterate();
        while (files.next(io) catch null) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.eql(u8, entry.name, strings_mod.file_name) and !languages.isLikeFile(entry.name)) continue;
            try self.scanFile(project, try self.arena.allocator().dupe(u8, entry.name));
        }
    }

    fn placesOf(self: *const ReferenceIndex, arena: Allocator, path: []const u8) error{OutOfMemory}![]const Place {
        var found: std.ArrayList(u32) = .empty;
        var users: Users = .{ .index = self, .path = path };
        while (users.next()) |note| try found.append(arena, note);
        std.mem.sortUnstable(u32, found.items, {}, std.sort.asc(u32));
        const places = try arena.alloc(Place, found.items.len);
        for (found.items, places) |note, *place| place.* = self.notes.items[note].place;
        return places;
    }

    fn usesOf(self: *const ReferenceIndex, arena: Allocator, project: *const project_mod.Project, open: []const Open, paths: []const []const u8) error{OutOfMemory}![]const Use {
        const uses = try arena.alloc(Use, paths.len);
        var idle: std.ArrayList([]const u8) = .empty;
        for (paths, uses) |path, *found| {
            const owner = describedBy(path) orelse "";
            found.* = self.useOf(path);
            if (!found.isNamed() and owner.len != 0 and project.exists(owner)) {
                found.* = try Use.only(arena, .{ .file = owner, .how = .describes });
                continue;
            }
            if (found.times == 0) try idle.append(arena, path);
        }
        const mentioned = try mentions.find(arena, blocking_io.io(), project.root, open, idle.items, .named);
        var next: usize = 0;
        for (uses) |*found| {
            if (found.times != 0) continue;
            const mention = mentioned[next];
            next += 1;
            const said = mention orelse continue;
            found.* = try Use.only(arena, .{ .file = said.file, .line = said.line, .how = if (said.word == null) .unread else .mentioned });
        }
        for (paths, uses) |path, *found| {
            if (found.times != 0 or !std.mem.startsWith(u8, path, asset_path.assets_dir ++ "/")) continue;
            if (std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".blend")) {
                found.* = .{ .times = 1, .named = 1, .how = .source };
            } else if (isLicence(path)) {
                const file = try fileBeside(arena, project, path) orelse continue;
                found.* = try Use.only(arena, .{ .file = file, .how = .beside });
            }
        }
        return uses;
    }

    /// The notes of one file: one name's after the other's.
    const Users = struct {
        index: *const ReferenceIndex,
        path: []const u8,
        at: u32 = no_note,
        /// Which name comes next: the whole, the completed, then each pattern.
        name: usize = 0,

        fn next(self: *Users) ?u32 {
            const index = self.index;
            while (true) {
                while (self.at != no_note) {
                    const found = self.at;
                    const note = &index.notes.items[found];
                    self.at = note.next;
                    // What a file says of itself is no use of it.
                    if (!std.mem.eql(u8, note.place.file, self.path)) return found;
                }
                if (self.name == 2 + index.built.count()) return null;
                if (self.names(self.name)) |named| self.at = named.first;
                self.name += 1;
            }
        }

        fn names(self: *const Users, which: usize) ?Named {
            const index = self.index;
            var buffer: [asset_path.max_path_len]u8 = undefined;
            switch (which) {
                0 => return index.whole.get(asset_path.normalize(&buffer, self.path) orelse return null),
                1 => return if (self.path.len > buffer.len) null else index.completed.get(std.ascii.lowerString(&buffer, self.path)),
                else => return if (built_names.fits(index.built.keys()[which - 2], self.path)) index.built.values()[which - 2] else null,
            }
        }
    };

    /// The external files every `.gltf` and `.glb` under `assets/` names, each
    /// counted once per model that names it — read from the model's JSON (a
    /// GLB's first chunk), through `gltf.externalPath`, so a URI that climbs
    /// out of the model's folder counts nothing — and the models others borrow
    /// their clips from (`clip_file.zig`).
    fn scanModels(self: *ReferenceIndex, project: *const project_mod.Project) error{OutOfMemory}!void {
        const allocator = self.arena.child_allocator;
        for (try self.filesIn(project, asset_path.assets_dir, "")) |name| {
            if (clip_file.modelOf(name) != null) try self.noteLenders(project, name);
            if (asset_path.kindOf(name) != .gltf) continue;
            const json = (try modelJson(allocator, project, name)) orelse continue;
            defer allocator.free(json);
            var parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            defer seen.deinit(allocator);
            inline for (.{ "buffers", "images" }) |list_name| {
                const list = parsed.value.object.get(list_name) orelse std.json.Value{ .null = {} };
                if (list == .array) {
                    for (list.array.items) |item| {
                        if (item != .object) continue;
                        const uri = item.object.get("uri") orelse continue;
                        if (uri != .string or std.mem.startsWith(u8, uri.string, "data:")) continue;
                        try self.noteModelFile(name, uri.string, &seen);
                    }
                }
            }
        }
    }

    /// The models a file of borrowed clips takes them from: without one, the
    /// character it is beside loses them.
    fn noteLenders(self: *ReferenceIndex, project: *const project_mod.Project, name: []const u8) error{OutOfMemory}!void {
        const allocator = self.arena.child_allocator;
        const bytes = project.readFile(allocator, name, clip_file.max_bytes) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory;
        };
        defer allocator.free(bytes);
        var problem: clip_file.Problem = .{};
        var file = clip_file.parse(allocator, bytes, &problem) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory;
        };
        defer file.deinit();
        for (file.lenders) |*lender| try self.noteFile(lender.file, .{ .file = name });
    }

    fn noteModelFile(self: *ReferenceIndex, model: []const u8, uri: []const u8, seen: *std.StringHashMapUnmanaged(void)) error{OutOfMemory}!void {
        const arena = self.arena.allocator();
        const relative = switch (try gltf.externalPath(arena, uri)) {
            .path => |path| path,
            .refused => return,
        };
        const folder = std.fs.path.dirnamePosix(model) orelse asset_path.assets_dir;
        const joined = try std.fmt.allocPrint(arena, "{s}/{s}", .{ folder, relative });
        // A model naming one file twice is one user of it.
        if ((try seen.getOrPut(self.arena.child_allocator, joined)).found_existing) return;
        try self.noteFile(joined, .{ .file = model });
    }

    /// The model each `.blend` is exported to: its next save makes it again.
    fn scanSources(self: *ReferenceIndex, project: *const project_mod.Project) error{OutOfMemory}!void {
        for (try self.filesIn(project, art.folder, ".blend")) |source| {
            const mapping = art.mappingFor(self.arena.allocator(), blocking_io.io(), project.root, source) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // Nothing is exported from it.
                error.BadTarget, error.BadSidecar => continue,
            };
            if (mapping.exports) try self.noteFile(mapping.to, .{ .file = source, .how = .made });
        }
    }

    /// Note the files that `text` names: it is a file's name itself, or has
    /// some in it. Not those that were noted with one of the texts `noted`.
    fn noteText(self: *ReferenceIndex, text: []const u8, noted: []const []const u8, place: Place) error{OutOfMemory}!void {
        if (!isNotedWith(noted, text)) try self.noteName(text, place);
        return self.noteWords(text, noted, place);
    }

    fn noteWords(self: *ReferenceIndex, text: []const u8, noted: []const []const u8, place: Place) error{OutOfMemory}!void {
        var words = built_names.wordsOf(text);
        while (words.next()) |word| if (!isNotedWith(noted, word)) try self.noteName(word, place);
    }

    /// Whether one of the texts `noted` names each file that `name` can mean.
    fn isNotedWith(noted: []const []const u8, name: []const u8) bool {
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const canonical = asset_path.normalize(&buffer, name) orelse return false;
        for (noted) |text| {
            if (isName(text) and built_names.fits(text, canonical)) return true;
            var words = built_names.wordsOf(text);
            while (words.next()) |word| if (built_names.fits(word, canonical)) return true;
        }
        return false;
    }

    /// Note a name as a file says it, when it is a file's: whole, or with
    /// `*` for the parts that are put in as the game runs. What stands before
    /// a `#` is a name of its own, a model with a node after it, unless only
    /// the whole has an ending: `C#4.wav` is no `C`. The model can come from
    /// a table, and its node end in a number: `assets/models/*#Head.001`.
    fn noteName(self: *ReferenceIndex, name: []const u8, place: Place) error{OutOfMemory}!void {
        if (!isName(name)) return;
        const before = asset_path.parseRef(name).path;
        if (built_names.isFile(name) and before.len != name.len) {
            const is_model = std.fs.path.extension(before).len != 0 or std.fs.path.extension(name).len == 0;
            if (is_model or (built_names.isPattern(before) and import_mod.classify(name) == null)) try self.notePath(before, place);
        }
        return self.notePath(name, place);
    }

    fn notePath(self: *ReferenceIndex, path: []const u8, place: Place) error{OutOfMemory}!void {
        const is_pattern = built_names.isPattern(path);
        // `"assets/foes/idle." .. kind` has the dot of its ending and no more.
        const has_ending = std.fs.path.extension(path).len > 1;
        if (is_pattern and (has_ending or std.mem.endsWith(u8, path, "*"))) return self.notePattern(path, place);
        if (!is_pattern and has_ending) return self.noteFile(path, place);
        // A folder, or how a name begins: the rest comes from somewhere else.
        var buffer: [asset_path.max_path_len + 1]u8 = undefined;
        if (path.len > asset_path.max_path_len) return;
        return self.notePattern(std.fmt.bufPrint(&buffer, "{s}*", .{path}) catch unreachable, place);
    }

    /// Note one of the texts that `joined` were put together from, when it is
    /// a file's name by itself or has one in it: what a game says about a
    /// picture, `"loading " .. "assets/a.png"`, is no name of a file, and
    /// names one.
    fn notePart(self: *ReferenceIndex, joined: []const []const u8, part: []const u8, place: Place) error{OutOfMemory}!void {
        const before = asset_path.parseRef(part).path;
        const path = if (std.fs.path.extension(before).len != 0) before else part;
        if (std.fs.path.extension(path).len != 0 and !isNotedWith(joined, path)) try self.noteName(part, place);
        return self.noteWords(part, joined, place);
    }

    /// Note what the engine makes of `name`, said without folder and ending,
    /// or of `written` where that says nothing.
    fn noteCompleted(self: *ReferenceIndex, completion: *const completed_names.Completion, name: []const u8, written: []const u8, place: Place) error{OutOfMemory}!void {
        var paths = completion.paths(name);
        if (paths.left == 0) paths = completion.paths(written);
        while (paths.next()) |path| {
            if (built_names.isPattern(path)) try self.notePattern(path, place) else try self.count(&self.completed, path, place);
        }
    }

    /// Note a file that is named from the folder of the one that names it.
    fn noteBeside(self: *ReferenceIndex, name: []const u8, place: Place) error{OutOfMemory}!void {
        // `@import("std")` is no file.
        if (!hasEnding(name)) return;
        const folder = std.fs.path.dirnamePosix(place.file) orelse return;
        const path = try std.fs.path.resolvePosix(self.arena.allocator(), &.{ folder, name });
        if (!asset_path.escapesProject(path)) try self.noteFile(path, place);
    }

    fn notePattern(self: *ReferenceIndex, pattern: []const u8, place: Place) error{OutOfMemory}!void {
        var fitting = place;
        fitting.how = .fits;
        return self.count(&self.built, pattern, fitting);
    }

    fn noteFile(self: *ReferenceIndex, path: []const u8, place: Place) error{OutOfMemory}!void {
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const canonical = asset_path.normalize(&buffer, path) orelse return;
        return self.count(&self.whole, canonical, place);
    }

    fn count(self: *ReferenceIndex, names: *Table, name: []const u8, place: Place) error{OutOfMemory}!void {
        const arena = self.arena.allocator();
        const last: u32 = @intCast(self.notes.items.len);
        if (names.getPtr(name)) |named| {
            if (named.last < self.known) return;
            self.notes.items[named.last].next = last;
            named.last = last;
        } else try names.put(arena, try arena.dupe(u8, name), .{ .first = last, .last = last });
        try self.notes.append(arena, .{ .place = place });
    }

    /// The files under `dir`, in an order that is the same everywhere: the
    /// index's own.
    fn filesIn(self: *ReferenceIndex, project: *const project_mod.Project, dir: []const u8, extension: []const u8) error{OutOfMemory}![]const []u8 {
        var names: std.ArrayList([]u8) = .empty;
        try listFiles(self.arena.allocator(), project, dir, extension, &names);
        return sorted(names.items);
    }

    fn sorted(names: [][]u8) []const []u8 {
        std.mem.sortUnstable([]u8, names, {}, struct {
            fn lessThan(_: void, left: []u8, right: []u8) bool {
                return std.mem.lessThan(u8, left, right);
            }
        }.lessThan);
        return names;
    }

    fn scanDir(self: *ReferenceIndex, project: *const project_mod.Project, open: []const Open, dir: []const u8, extension: []const u8) error{OutOfMemory}!void {
        files: for (try self.filesIn(project, dir, extension)) |name| {
            for (open) |*scene| if (std.mem.eql(u8, scene.path, name)) continue :files;
            try self.scanFile(project, name);
        }
    }

    fn scanScripts(self: *ReferenceIndex, project: *const project_mod.Project) error{OutOfMemory}!void {
        var names: std.ArrayList([]u8) = .empty;
        try listScripts(self.arena.allocator(), project, &names);
        for (sorted(names.items)) |name| try self.scanFile(project, name);
    }

    /// A scene that is open, as it is now.
    fn scanOpen(self: *ReferenceIndex, scene: *const Open) error{OutOfMemory}!void {
        const first = self.notes.items.len;
        try self.scanJson(try self.arena.allocator().dupe(u8, scene.name()), scene.text);
        // One that was never saved has no lines to look at.
        if (scene.path.len == 0) for (self.notes.items[first..]) |*note| {
            note.place.line = 0;
        };
    }

    /// `name` is the index's own, or a literal.
    fn scanFile(self: *ReferenceIndex, project: *const project_mod.Project, name: []const u8) error{OutOfMemory}!void {
        // A sidecar describes its own asset; counting that would make every
        // asset with settings, and every made sound, look used.
        if (import_settings.isSidecar(name) or sound_recipe.isRecipe(name)) return;
        // A file that cannot be read contributes nothing; running out of
        // memory is not "cannot be read" — a count that silently skipped
        // a script would let `asset rm` delete a sound the game plays.
        const allocator = self.arena.child_allocator;
        const bytes = project.readFile(allocator, name, max_scan_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        defer allocator.free(bytes);
        if (std.ascii.endsWithIgnoreCase(name, ".json")) return self.scanJson(name, bytes);
        return self.scanText(.{ .file = name, .line = 1 }, bytes);
    }

    /// Every value of a file of JSON. What a value is called by, its key, is no
    /// file to the engine; a key that has a file's name is one `usesOf` finds.
    fn scanJson(self: *ReferenceIndex, file: []const u8, bytes: []const u8) error{OutOfMemory}!void {
        const allocator = self.arena.child_allocator;
        var scanner: std.json.Scanner = .initCompleteInput(allocator, bytes);
        defer scanner.deinit();
        var walk: Walk = .{ .index = self, .is_manifest = std.mem.eql(u8, file, manifest_mod.file_name) };
        var place: Place = .{ .file = file, .line = 1 };
        while (true) {
            const began = scanner.cursor;
            const token = scanner.nextAllocMax(allocator, .alloc_if_needed, bytes.len) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // One somebody is still writing names what it names.
                else => return self.scanText(place, bytes[began..]),
            };
            defer if (token == .allocated_string) allocator.free(token.allocated_string);
            place.line += @intCast(std.mem.countScalar(u8, bytes[began..scanner.cursor], '\n'));
            const text = switch (token) {
                .end_of_document => return,
                .string => |text| text,
                .allocated_string => |text| text,
                else => {
                    try walk.step(token, place);
                    continue;
                },
            };
            const after = std.mem.trimStart(u8, bytes[scanner.cursor..], " \t\r\n");
            if (after.len != 0 and after[0] == ':') {
                try walk.named(text);
                continue;
            }
            place.of = "";
            try walk.value(text, place);
            place.of = walk.setting;
            var names: built_names.Names = undefined;
            // A long one is no name of a file, and can have some in it.
            try self.noteText(if (text.len > asset_path.max_path_len) text else built_names.read(&names, text), &.{}, place);
        }
    }

    /// Every quoted text of a file of code that looks like an asset
    /// reference, or is put together into one. Deliberately crude: the point
    /// is "does anything mention this file", and a false positive costs a
    /// `--force`, while a false negative costs a broken game.
    fn scanText(self: *ReferenceIndex, begins: Place, bytes: []const u8) error{OutOfMemory}!void {
        const is_lua = std.ascii.endsWithIgnoreCase(begins.file, ".lua");
        const is_native = std.ascii.endsWithIgnoreCase(begins.file, ".zig");
        var said: [completed_names.in_code.len]completed_names.Completion.Where = @splat(.nowhere);
        if (is_lua) for (&completed_names.in_code, &said) |*completion, *where| {
            where.* = completion.in(bytes);
        };
        var place = begins;
        var before: []const u8 = "";
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| : (place.line += 1) {
            defer before = line;
            var names: built_names.Names = .{ .line = line, .before = before };
            while (names.next()) |name| {
                var again: built_names.Names = undefined;
                const written = names.withText(&again);
                for (&completed_names.in_code, said) |*completion, where| {
                    if (where == .nowhere) continue;
                    var completed = place;
                    if (!std.mem.eql(u8, names.call(), completion.word)) {
                        if (where != .anywhere) continue;
                        completed.how = .fits;
                    }
                    try self.noteCompleted(completion, name, written.name(), completed);
                }
                if (is_native and std.mem.eql(u8, names.call(), "import")) try self.noteBeside(name, place);
                var put_in: [built_names.Names.max_put_in]u8 = undefined;
                if (names.putIn(&put_in) orelse written.putIn(&put_in)) |pattern| {
                    try self.notePattern(pattern, place);
                    // What it is put into can be a text: `<img src=assets/key_*.png>`.
                    try self.noteWords(pattern, &.{}, place);
                    continue;
                }
                if (names.isTest() and !built_names.isWhole(name)) continue;
                const both = [_][]const u8{ name, written.name() };
                const joined: []const []const u8 = if (names.left_out) both[0..2] else both[0..1];
                for (joined, 0..) |text, index| try self.noteText(text, joined[0..index], place);
                var parts = names.parts();
                while (parts.next()) |part| try self.notePart(joined, part, place);
            }
        }
    }
};

/// Where the reading of a file of JSON is: whose the texts are that come next.
const Walk = struct {
    index: *ReferenceIndex,
    is_manifest: bool,
    /// The objects and lists it is in, the outermost first. What lies deeper
    /// is told apart no more.
    around: [32]Frame = undefined,
    depth: usize = 0,
    /// What the next value is called by.
    key: Key = .other,
    /// The setting of `project.json` it is in, or "".
    setting: []const u8 = "",

    const Key = enum { other, name, path, screens, quests, components, prefab, do, target, timeline, talk, screen };

    const Frame = struct {
        is_object: bool,
        /// It is what `screens` or `quests` holds, the list or a row of it: of which kind
        /// of file a row's `name` is the name.
        lists: ?*const completed_names.Completion,
        /// The first note that is made in it.
        note: usize,
        /// What it calls itself, and on which line.
        name: []const u8 = "",
        line: u32 = 0,
        is_entity: bool = false,
        has_path: bool = false,
        /// What a row does, and to whom.
        does: []const u8 = "",
        target: []const u8 = "",
    };

    fn top(self: *Walk) ?*Frame {
        return if (self.depth == 0 or self.depth > self.around.len) null else &self.around[self.depth - 1];
    }

    /// The reading comes to a value that is no text, or to the end of one.
    fn step(self: *Walk, token: std.json.Token, place: Place) error{OutOfMemory}!void {
        switch (token) {
            .object_begin, .array_begin => {
                const lists: ?*const completed_names.Completion = if (self.top()) |outer| (if (!outer.is_object) outer.lists else switch (self.key) {
                    .screens => &completed_names.screen,
                    .quests => &completed_names.quest,
                    else => null,
                }) else null;
                self.depth += 1;
                if (self.top()) |frame| frame.* = .{ .is_object = token == .object_begin, .lists = lists, .note = self.index.notes.items.len };
            },
            .object_end, .array_end => {
                if (self.top()) |frame| try self.leave(frame, place);
                self.depth -= 1;
            },
            else => {},
        }
    }

    fn leave(self: *Walk, frame: *const Frame, place: Place) error{OutOfMemory}!void {
        if (frame.target.len > 0) if (completed_names.targetOf(frame.does)) |completion| {
            try self.index.noteCompleted(completion, frame.target, frame.target, .{ .file = place.file, .line = place.line });
        };
        if (!frame.is_object or frame.name.len == 0) return;
        // Nothing but a row of a `Screens` shows a screen by its name.
        if (!frame.has_path) if (frame.lists) |completion| {
            try self.index.noteCompleted(completion, frame.name, frame.name, .{ .file = place.file, .line = frame.line });
        };
        if (!frame.is_entity) return;
        const name = try self.index.arena.allocator().dupe(u8, frame.name);
        for (self.index.notes.items[frame.note..]) |*note| if (note.place.of.len == 0) {
            note.place.of = name;
        };
    }

    /// What the next value is called by.
    fn named(self: *Walk, key: []const u8) error{OutOfMemory}!void {
        self.key = std.meta.stringToEnum(Key, key) orelse .other;
        if (self.is_manifest and self.depth == 1) self.setting = try self.index.arena.allocator().dupe(u8, key);
        const frame = self.top() orelse return;
        if (self.key == .components or self.key == .prefab) frame.is_entity = true;
    }

    fn value(self: *Walk, text: []const u8, place: Place) error{OutOfMemory}!void {
        const frame = self.top() orelse return;
        // One thing a line of a story does, or one of a list of them.
        if (completed_names.done(text)) |known| try self.index.noteCompleted(known[0], known[1], known[1], place);
        if (!frame.is_object or text.len == 0) return;
        switch (self.key) {
            .path => frame.has_path = true,
            .name => {
                frame.name = try self.index.arena.allocator().dupe(u8, text);
                frame.line = place.line;
            },
            .do => frame.does = try self.index.arena.allocator().dupe(u8, text),
            .target => frame.target = try self.index.arena.allocator().dupe(u8, text),
            // The rows of a time line that bring another file.
            .timeline => try self.index.noteCompleted(&completed_names.timeline, text, text, place),
            .talk => try self.index.noteCompleted(&completed_names.talk, text, text, place),
            .screen => try self.index.noteCompleted(&completed_names.screen, text, text, place),
            else => {},
        }
    }
};

/// The folders of a project whose files are no assets.
const own_folders = [_][]const u8{ scripts_dir, prefabs_dir, scenes_dir, timelines_dir, talks_dir, quests_dir, "ui", "data", "snapshots", "src", "tests", "tools", art.folder };

/// Whether `name` is any file's of the project: an asset's, or a script's, a
/// prefab's, a screen's.
fn isName(name: []const u8) bool {
    return built_names.isFile(name) or hasEnding(name) or isInOwnFolder(name);
}

/// Whether `name` is in one of them: `prefabs/enemies/`, `ui/`.
fn isInOwnFolder(name: []const u8) bool {
    for (own_folders) |folder| if (name.len > folder.len and name[folder.len] == '/' and std.mem.startsWith(u8, name, folder)) return true;
    return false;
}

/// Whether `name` ends as a file does: `coin.lua`, `wave_*.json`.
fn hasEnding(name: []const u8) bool {
    const ending = std.fs.path.extension(name);
    if (ending.len < 3 or ending.len > 9) return false;
    var has_letter = false;
    for (ending[1..]) |byte| {
        if (!std.ascii.isAlphanumeric(byte)) return false;
        has_letter = has_letter or std.ascii.isAlphabetic(byte);
    }
    return has_letter;
}

/// The JSON of a model under the project: a `.gltf` whole, a `.glb`'s first
/// chunk (read alone, so a big binary is never loaded to find its URIs).
/// Null when it is neither, or too big to be a model's description.
pub fn modelJson(allocator: Allocator, project: *const project_mod.Project, rel: []const u8) error{OutOfMemory}!?[]u8 {
    const io = blocking_io.io();
    const absolute = project.resolve(allocator, rel) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathEscapesProject => return null,
    };
    defer allocator.free(absolute);
    var file = std.Io.Dir.cwd().openFile(io, absolute, .{}) catch return null;
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var header: [20]u8 = undefined;
    const got = reader.interface.readSliceShort(&header) catch return null;
    if (got >= 4 and std.mem.eql(u8, header[0..4], "glTF")) {
        if (got < 20) return null;
        const length = std.mem.readInt(u32, header[12..16], .little);
        const kind = std.mem.readInt(u32, header[16..20], .little);
        // The first chunk of a GLB is its JSON (`0x4E4F534A`, "JSON").
        if (kind != 0x4E4F534A or length > max_scan_bytes) return null;
        const json = try allocator.alloc(u8, length);
        reader.interface.readSliceAll(json) catch {
            allocator.free(json);
            return null;
        };
        return json;
    }
    // A `.gltf` is its JSON, whole.
    return project.readFile(allocator, rel, max_scan_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

/// Project-relative paths of the files directly under `rel` (and its
/// subdirectories) ending in `extension`. Caller frees each name and the list.
/// A folder that begins with a dot is left out: the `.git` of a repository
/// inside `assets/` holds none of the game's files.
pub fn listFiles(
    allocator: Allocator,
    project: *const project_mod.Project,
    rel: []const u8,
    extension: []const u8,
    out: *std.ArrayList([]u8),
) error{OutOfMemory}!void {
    const io = blocking_io.io();
    const absolute = project.resolve(allocator, rel) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathEscapesProject => return,
    };
    defer allocator.free(absolute);
    var dir = std.Io.Dir.cwd().openDir(io, absolute, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var walker = dir.walkSelectively(allocator) catch return error.OutOfMemory;
    defer folder_walk.end(&walker, io);
    while (walker.next(io) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    }) |entry| {
        if (entry.kind == .directory and entry.basename[0] != '.') walker.enter(io, entry) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
        if (entry.kind != .file) continue;
        if (extension.len != 0 and !std.ascii.endsWithIgnoreCase(entry.basename, extension)) continue;
        const joined = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ rel, entry.path });
        // Owned by `out` once appended; until then, by this iteration.
        errdefer allocator.free(joined);
        for (joined) |*byte| {
            if (byte.* == '\\') byte.* = '/';
        }
        try out.append(allocator, joined);
    }
}

/// Project-relative paths of every Lua file of the project: `zigame.require`
/// reads one in any folder. Caller frees each name and the list.
pub fn listScripts(allocator: Allocator, project: *const project_mod.Project, out: *std.ArrayList([]u8)) error{OutOfMemory}!void {
    const io = blocking_io.io();
    var root = std.Io.Dir.cwd().openDir(io, project.root, .{ .iterate = true }) catch return;
    defer root.close(io);
    var walker = try root.walkSelectively(allocator);
    defer folder_walk.end(&walker, io);
    while (true) {
        const entry = walker.next(io) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // The folder it was in is left out, and the others are not.
            else => continue,
        } orelse break;
        switch (entry.kind) {
            .directory => if (!mentions.isWorkshop(entry.basename, entry.depth() - 1)) walker.enter(io, entry) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            },
            .file => if (std.ascii.endsWithIgnoreCase(entry.basename, ".lua")) {
                const name = try allocator.dupe(u8, entry.path);
                errdefer allocator.free(name);
                std.mem.replaceScalar(u8, name, '\\', '/');
                try out.append(allocator, name);
            },
            else => {},
        }
    }
}

test {
    _ = built_names;
    _ = completed_names;
    _ = @import("usage_tests.zig");
    _ = @import("usage_users_tests.zig");
}
