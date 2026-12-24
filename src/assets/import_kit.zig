//! **Bringing a whole kit in at once** (docs/ASSETS.md → "Importing a kit"): many
//! files, a folder or a ZIP — a Kenney or Quaternius pack, a Poly Haven
//! download, the files the agent fetched — in one call, landing in a layout a
//! person recognises, each file proven to be what its name says, nothing
//! copied twice, and one report of what landed.
//!
//! **The layout.** A folder or an archive is a kit: its files land under
//! `assets/<kit>/` (the folder's name, the archive's single top folder or its
//! name, or the caller's `into`) **keeping the kit's own relative paths** —
//! which is what keeps a Kenney GLB's `Textures/colormap.png` resolving next to
//! it — minus the folders every imported file shares: a kit whose GLBs sit in
//! `Models/GLB format/` lands as `assets/<kit>/block.glb` and
//! `assets/<kit>/Textures/colormap.png`. A loose file lands where
//! `import_asset` puts it (`assets/<kind>/<name>`), or under `into`.
//!
//! **What is taken.** Every file whose extension the engine imports, of the
//! kinds asked for (`Options.kinds`), under `within` when given — and every
//! file a taken model names (a `.bin`, a texture), whatever its kind, because
//! the model does not load without it. FBX, OBJ, Blender files, previews of
//! kinds not asked for and anything the engine cannot read are listed as
//! skipped with the reason, never guessed at.
//!
//! **Nothing twice, nothing overwritten.** A file whose bytes the project
//! already holds is not copied (its existing path is reported), unless a model
//! needs it at its own relative path. A kit folder that would overwrite
//! different bytes moves to `assets/<kit>_2/`; the same kit imported twice
//! lands in the same folder and writes nothing.
//!
//! **Decided, and written down.** A model measured in centimetres or
//! millimetres (`import.unitScaleFor`), or one the caller asked to stand
//! `fit_height` metres tall, gets the scale in its sidecar — so every use of
//! the file is the right size, not just one entity. A texture with a sprite
//! sheet's gutters gets its grid. A kit's own licence file (`License.txt`)
//! names its licence when it names exactly one (`credits.detectLicense`).
//!
//! Core layer: files and bytes only. The ops layer (`Session.importAssets`)
//! registers fonts, records credits and makes the one checkpoint.
const std = @import("std");
const import_mod = @import("import.zig");
const gltf = @import("gltf.zig");
const zip = @import("zip_reader.zig");
const credits_mod = @import("credits.zig");
const import_settings = @import("import_settings.zig");
const mip_chain = @import("mip_chain.zig");
const kit_models = @import("import_kit_models.zig");
const model_convert = @import("model_convert.zig");
const converted_import = @import("converted_import.zig");
const asset_path = @import("asset_path.zig");
const project_mod = @import("../project/project.zig");
const picture = @import("../image/picture.zig");
const blocking_io = @import("../util/blocking_io.zig");
const folder_walk = @import("../util/folder_walk.zig");

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Kind = import_mod.Kind;

/// The most one call reads into memory, every file together.
pub const max_kit_bytes: u64 = 1024 * 1024 * 1024;

/// The most files one folder source may hold (a source that holds more is
/// not a kit — it is somebody's whole Downloads folder).
pub const max_folder_files: usize = 20_000;

/// The longest path a component's string field holds (`MeshRenderer.mesh`,
/// `AudioSource.clip`, `Sprite.texture` are 128 bytes): a file placed deeper
/// is warned about, since nothing could name it.
pub const max_component_path: usize = 127;

/// Which kinds a call takes. A file a taken model needs comes along whatever
/// its kind.
pub const KindFilter = struct {
    texture: bool = true,
    model: bool = true,
    sound: bool = true,
    font: bool = true,
    hdri: bool = true,

    /// Nothing is taken: the starting point `parse` adds to.
    pub const none: KindFilter = .{ .texture = false, .model = false, .sound = false, .font = false, .hdri = false };

    pub fn allows(self: KindFilter, kind: Kind) bool {
        return switch (kind) {
            .texture => self.texture,
            .model => self.model,
            .sound => self.sound,
            .font => self.font,
            .hdri => self.hdri,
        };
    }

    /// `model,texture` (or `models,textures`): the kinds named; null when a
    /// word names no kind.
    pub fn parse(list: []const u8) ?KindFilter {
        const Word = struct { text: []const u8, kind: Kind };
        const words_known = [_]Word{
            .{ .text = "texture", .kind = .texture }, .{ .text = "textures", .kind = .texture },
            .{ .text = "image", .kind = .texture },   .{ .text = "images", .kind = .texture },
            .{ .text = "picture", .kind = .texture }, .{ .text = "pictures", .kind = .texture },
            .{ .text = "model", .kind = .model },     .{ .text = "models", .kind = .model },
            .{ .text = "mesh", .kind = .model },      .{ .text = "meshes", .kind = .model },
            .{ .text = "sound", .kind = .sound },     .{ .text = "sounds", .kind = .sound },
            .{ .text = "audio", .kind = .sound },     .{ .text = "font", .kind = .font },
            .{ .text = "fonts", .kind = .font },      .{ .text = "hdri", .kind = .hdri },
            .{ .text = "hdris", .kind = .hdri },      .{ .text = "sky", .kind = .hdri },
            .{ .text = "skies", .kind = .hdri },
        };
        var filter = KindFilter.none;
        var words = std.mem.tokenizeAny(u8, list, ", ");
        var any = false;
        while (words.next()) |word| {
            const known = for (words_known) |candidate| {
                if (std.ascii.eqlIgnoreCase(candidate.text, word)) break candidate.kind;
            } else return null;
            switch (known) {
                .texture => filter.texture = true,
                .model => filter.model = true,
                .sound => filter.sound = true,
                .font => filter.font = true,
                .hdri => filter.hdri = true,
            }
            any = true;
        }
        return if (any) filter else null;
    }
};

/// One thing the caller named.
pub const Source = union(enum) {
    /// A file, a folder or a `.zip` on disk: absolute, or relative to the
    /// process's working directory (it lives outside the project).
    path: []const u8,
    /// Bytes already in memory — a download. `name` says what they are
    /// (`kit.zip`, `fox.glb`); the bytes are borrowed for the call.
    memory: struct { name: []const u8, bytes: []const u8 },
};

pub const Options = struct {
    /// The folder under `assets/` everything lands in (`kenney`,
    /// `kits/nature`); null keeps each kit's own name and puts a loose file in
    /// its kind's folder.
    into: ?[]const u8 = null,
    kinds: KindFilter = .{},
    /// Only this folder inside a kit (`Models/GLB format`).
    within: ?[]const u8 = null,
    /// Stand every model taken this tall, in metres, through its sidecar
    /// `scale`; null lets the units ladder decide.
    fit_height: ?f32 = null,
    /// What turns a kit's FBX and OBJ models into `.glb`; null leaves them
    /// behind as files the engine does not read.
    converter: ?model_convert.Converter = null,
    limits: zip.Limits = .{},
};

/// One file the call brought in (or found already there).
pub const Placed = struct {
    /// Project-relative, forward slashes.
    path: []const u8,
    /// What the engine reads it as; null for a file a model needs that is not
    /// an asset kind of its own (a `.bin`).
    kind: ?Kind,
    bytes: u64,
    /// The project already held these bytes: nothing was written and `path`
    /// is where they already are.
    deduplicated: bool,
    /// A file that was here has new bytes: the same original had been imported
    /// before, or a packed model of the project's own was converted.
    replaced: bool = false,
    /// Brought because a model names it.
    dependency: bool = false,
    /// A model's size in metres as it will load (its sidecar applied).
    size: ?[3]f32 = null,
    /// The scale this import wrote into the model's sidecar; 1 when none.
    scale: f32 = 1,
};

/// A file of a source that did not come in, and why.
pub const Skipped = struct {
    /// Its path inside the source (or the source itself).
    name: []const u8,
    reason: []const u8,
};

/// A licence a kit's own licence file names.
pub const Detected = struct {
    /// The kit's folder, as a credits record names it (`assets/kit/`).
    folder: []const u8,
    license: []const u8,
    /// The file it was read from, inside the kit.
    file: []const u8,
};

/// What the call did. Owns every string.
pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    /// Every kit folder files landed in (`assets/kenney_platformer-kit`).
    folders: []const []const u8 = &.{},
    placed: []const Placed = &.{},
    skipped: []const Skipped = &.{},
    warnings: []const []const u8 = &.{},
    detected: []const Detected = &.{},
    /// The paths a credit for this call should be recorded on: each kit
    /// folder (ending in `/`) and each file that landed outside one.
    credit_paths: []const []const u8 = &.{},

    pub fn deinit(self: *Report) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// How many files were written (not already there).
    pub fn written(self: *const Report) usize {
        var count: usize = 0;
        for (self.placed) |item| {
            if (!item.deduplicated) count += 1;
        }
        return count;
    }
};

pub const Error = error{
    /// A source does not exist or could not be read (`Diag` names it).
    SourceUnreadable,
    /// A `.zip` the reader refused (`Diag` says why — a name that climbs out,
    /// a size that lies).
    BadArchive,
    /// More than `max_kit_bytes`, or a folder of more than
    /// `max_folder_files`.
    TooLarge,
    /// `into` or `within` is not a folder name the project can hold.
    InvalidOption,
    /// The project was opened read-only.
    ReadOnlyProject,
    OutOfMemory,
};

/// Why a whole call was refused.
pub const Diag = struct {
    buffer: [320]u8 = undefined,
    length: usize = 0,

    pub fn set(self: *Diag, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&self.buffer, fmt, args) catch return;
        self.length = text.len;
    }

    pub fn message(self: *const Diag) []const u8 {
        return self.buffer[0..self.length];
    }
};

// ─── Where a file's bytes are ───────────────────────────────────────────────

const Origin = union(enum) {
    /// An absolute (or working-directory-relative) path on disk.
    disk: []const u8,
    /// An entry of an archive held by the importer.
    archive: struct { archive: *const zip.Archive, index: usize },
    memory: []const u8,
};

pub const KitFile = struct {
    /// Path inside the group, `/`-separated.
    rel: []const u8,
    origin: Origin,
    /// Read when needed.
    bytes: ?[]const u8 = null,
    /// Taken: an asset of an allowed kind (under `within`).
    selected: bool = false,
    /// A taken model names it.
    dependency: bool = false,
    /// A model that names it was written (so it must be written too).
    needed: bool = false,
    kind: ?Kind = null,
    model_info: ?import_mod.Info = null,
    /// Where it lands, project-relative.
    destination: []const u8 = "",
    skipped: bool = false,
    /// The models that name this file (indices into the group).
    users: std.ArrayList(usize) = .empty,
    /// Files this model names (indices into the group).
    needs: std.ArrayList(usize) = .empty,
    /// Read into something else this import made, so not left behind.
    used: bool = false,
    /// What this model was before the import converted it.
    made: ?kit_models.Made = null,
    /// A packed model of the project's own, converted where it is.
    converted_here: bool = false,
};

pub const Group = struct {
    /// The kit's name ("" for a loose file).
    name: []const u8,
    loose: bool,
    /// What the source was called, for the report.
    label: []const u8,
    files: std.ArrayList(KitFile) = .empty,
    /// The folder a loose disk model's own files are read from.
    disk_dir: ?[]const u8 = null,
    /// `assets/<kit>`: where the kit's files land.
    root: []const u8 = "",

    pub fn find(self: *const Group, rel: []const u8) ?usize {
        for (self.files.items, 0..) |file, index| {
            if (std.mem.eql(u8, file.rel, rel)) return index;
        }
        return null;
    }
};

pub const Importer = struct {
    /// Report-owned memory.
    out: Allocator,
    /// Scratch for the call, freed at the end.
    scratch: Allocator,
    project: *const project_mod.Project,
    options: Options,
    diag: *Diag,
    groups: std.ArrayList(Group) = .empty,
    archives: std.ArrayList(*zip.Archive) = .empty,
    placed: std.ArrayList(Placed) = .empty,
    skipped: std.ArrayList(Skipped) = .empty,
    warnings: std.ArrayList([]const u8) = .empty,
    detected: std.ArrayList(Detected) = .empty,
    folders: std.ArrayList([]const u8) = .empty,
    credit_paths: std.ArrayList([]const u8) = .empty,
    content: ContentIndex,
    total_read: u64 = 0,
    /// Every destination an earlier source of this call already claimed
    /// (lower-cased: one file on Windows and macOS), with the bytes it gets.
    planned: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// What the models ask for that the engine leaves out (`gltf.Notes`), each
    /// said once for the call however many models of a kit ask for it.
    model_notes: std.StringArrayHashMapUnmanaged(ModelNote) = .empty,

    const ModelNote = struct { first: []const u8, models: u32 };

    fn noteModel(self: *Importer, rel: []const u8, notes: *const gltf.Notes) Error!void {
        var lines = notes.lines();
        while (lines.next()) |line| {
            const entry = try self.model_notes.getOrPut(self.scratch, line);
            if (entry.found_existing) {
                entry.value_ptr.models += 1;
                continue;
            }
            entry.key_ptr.* = try self.scratch.dupe(u8, line);
            entry.value_ptr.* = .{ .first = rel, .models = 1 };
        }
    }

    fn warnModelNotes(self: *Importer) Error!void {
        for (self.model_notes.keys(), self.model_notes.values()) |line, note| {
            if (note.models == 1)
                try self.warn("{s}: {s}", .{ note.first, line })
            else
                try self.warn("{s} and {d} more: {s}", .{ note.first, note.models - 1, line });
        }
    }

    /// Whether `destination` is claimed by an earlier source with other bytes.
    fn plannedOther(self: *Importer, destination: []const u8, bytes: []const u8) Error!bool {
        const key = try std.ascii.allocLowerString(self.scratch, destination);
        const claimed = self.planned.get(key) orelse return false;
        return !std.mem.eql(u8, claimed, bytes);
    }

    fn claim(self: *Importer, group: *const Group) Error!void {
        for (group.files.items) |file| {
            if (file.destination.len == 0 or file.skipped) continue;
            const bytes = file.bytes orelse continue;
            const key = try std.ascii.allocLowerString(self.scratch, file.destination);
            const entry = try self.planned.getOrPut(self.scratch, key);
            if (!entry.found_existing) entry.value_ptr.* = bytes;
        }
    }

    pub fn warn(self: *Importer, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        try self.warnings.append(self.out, try std.fmt.allocPrint(self.out, fmt, args));
    }

    pub fn skip(self: *Importer, name: []const u8, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        try self.skipped.append(self.out, .{
            .name = try self.out.dupe(u8, name),
            .reason = try std.fmt.allocPrint(self.out, fmt, args),
        });
    }

    // ─── 1. Sources into groups ─────────────────────────────────────────

    fn addSource(self: *Importer, source: Source) Error!void {
        switch (source) {
            .memory => |held| {
                if (isZipName(held.name)) return self.addArchive(held.name, held.bytes);
                return self.addLoose(held.name, .{ .memory = held.bytes }, null);
            },
            .path => |path| {
                const io = blocking_io.io();
                if (std.Io.Dir.cwd().openDir(io, path, .{})) |opened| {
                    var dir = opened;
                    dir.close(io);
                    return self.addFolder(path);
                } else |_| {}
                const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| {
                    self.diag.set("cannot read {s} ({s})", .{ path, @errorName(err) });
                    return error.SourceUnreadable;
                };
                if (isZipName(path)) {
                    if (stat.size > max_kit_bytes) {
                        self.diag.set("{s} is larger than {d} MB", .{ path, max_kit_bytes >> 20 });
                        return error.TooLarge;
                    }
                    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, self.scratch, .limited(max_kit_bytes)) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => {
                            self.diag.set("cannot read {s} ({s})", .{ path, @errorName(err) });
                            return error.SourceUnreadable;
                        },
                    };
                    return self.addArchive(path, bytes);
                }
                return self.addLoose(std.fs.path.basename(path), .{ .disk = path }, std.fs.path.dirname(path) orelse ".");
            },
        }
    }

    fn addLoose(self: *Importer, name: []const u8, origin: Origin, disk_dir: ?[]const u8) Error!void {
        var group = Group{ .name = "", .loose = true, .label = try self.out.dupe(u8, name), .disk_dir = disk_dir };
        try group.files.append(self.scratch, .{ .rel = try self.scratch.dupe(u8, std.fs.path.basename(name)), .origin = origin });
        try self.groups.append(self.scratch, group);
    }

    fn addFolder(self: *Importer, path: []const u8) Error!void {
        const io = blocking_io.io();
        var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| {
            self.diag.set("cannot open {s} ({s})", .{ path, @errorName(err) });
            return error.SourceUnreadable;
        };
        defer dir.close(io);
        const trimmed = std.mem.trimEnd(u8, path, "/\\");
        var group = Group{ .name = try self.scratch.dupe(u8, std.fs.path.basename(trimmed)), .loose = false, .label = try self.out.dupe(u8, path) };
        var walker = dir.walk(self.scratch) catch return error.OutOfMemory;
        defer folder_walk.end(&walker, io);
        while (walker.next(io) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                self.diag.set("cannot read {s} ({s})", .{ path, @errorName(err) });
                return error.SourceUnreadable;
            },
        }) |entry| {
            // A symbolic link is never followed: a kit is its own files.
            if (entry.kind != .file) continue;
            const rel = try self.scratch.dupe(u8, entry.path);
            std.mem.replaceScalar(u8, rel, '\\', '/');
            if (hiddenPath(rel)) continue;
            if (group.files.items.len >= max_folder_files) {
                self.diag.set("{s} holds more than {d} files; point at the kit's own folder", .{ path, max_folder_files });
                return error.TooLarge;
            }
            const absolute = try std.fs.path.join(self.scratch, &.{ path, entry.path });
            try group.files.append(self.scratch, .{ .rel = rel, .origin = .{ .disk = absolute } });
        }
        sortFiles(group.files.items);
        try self.groups.append(self.scratch, group);
    }

    fn addArchive(self: *Importer, label: []const u8, bytes: []const u8) Error!void {
        const archive = try self.scratch.create(zip.Archive);
        var zip_diag = zip.Diag{};
        archive.* = zip.Archive.open(self.scratch, bytes, self.options.limits, &zip_diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                self.diag.set("{s}: {s}", .{ std.fs.path.basename(label), zip_diag.message() });
                return error.BadArchive;
            },
        };
        try self.archives.append(self.scratch, archive);

        // A kit zipped with its folder inside (`kit.zip` holding `kit/…`) is
        // that folder; one with its files at the top is named after the file.
        var top: ?[]const u8 = null;
        var shared = true;
        for (archive.entries) |entry| {
            if (hiddenPath(entry.name)) continue;
            const slash = std.mem.indexOfScalar(u8, entry.name, '/') orelse {
                shared = false;
                break;
            };
            const first = entry.name[0..slash];
            if (top) |seen| {
                if (!std.mem.eql(u8, seen, first)) {
                    shared = false;
                    break;
                }
            } else top = first;
        }
        const strip: []const u8 = if (shared and top != null) top.? else "";
        const stem = std.fs.path.stem(std.fs.path.basename(label));
        var group = Group{
            .name = try self.scratch.dupe(u8, if (strip.len > 0) strip else stem),
            .loose = false,
            .label = try self.out.dupe(u8, std.fs.path.basename(label)),
        };
        for (archive.entries, 0..) |entry, index| {
            if (hiddenPath(entry.name)) continue;
            const rel = if (strip.len > 0) entry.name[strip.len + 1 ..] else entry.name;
            try group.files.append(self.scratch, .{ .rel = rel, .origin = .{ .archive = .{ .archive = archive, .index = index } } });
        }
        sortFiles(group.files.items);
        try self.groups.append(self.scratch, group);
    }

    // ─── Reading ────────────────────────────────────────────────────────

    const ReadFailure = error{ Unreadable, TooLarge, OutOfMemory };

    /// The bytes of `file`, read once and kept for the call.
    pub fn bytesOf(self: *Importer, file: *KitFile) ReadFailure![]const u8 {
        if (file.bytes) |held| return held;
        const bytes: []const u8 = switch (file.origin) {
            .memory => |held| held,
            .disk => |path| std.Io.Dir.cwd().readFileAlloc(blocking_io.io(), path, self.scratch, .limited(import_mod.max_asset_bytes)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.StreamTooLong => return error.TooLarge,
                else => return error.Unreadable,
            },
            .archive => |entry| entry.archive.read(self.scratch, entry.index, self.options.limits) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooLarge => return error.TooLarge,
                else => return error.Unreadable,
            },
        };
        self.total_read += bytes.len;
        if (self.total_read > max_kit_bytes) return error.TooLarge;
        file.bytes = bytes;
        return bytes;
    }

    // ─── 2. What is taken ───────────────────────────────────────────────

    fn select(self: *Importer, group: *Group) Error!void {
        var within_buffer: [asset_path.max_path_len]u8 = undefined;
        const within: ?[]const u8 = if (self.options.within) |text| blk: {
            if (group.loose) break :blk null;
            break :blk try normalizeWithin(&within_buffer, text, self.diag);
        } else null;
        var any_within = within == null;
        for (group.files.items) |*file| {
            if (within) |prefix| {
                if (!underFolder(file.rel, prefix)) continue;
                any_within = true;
            }
            const kind = import_mod.classify(file.rel) orelse
                if (self.options.converter != null and model_convert.formatOf(file.rel) != null) Kind.model else continue;
            file.kind = kind;
            if (!self.options.kinds.allows(kind)) continue;
            file.selected = true;
        }
        if (!any_within) try self.warn("{s} holds nothing under {s}", .{ group.label, within.? });
    }

    // ─── 3. Models: measured, and what they need ────────────────────────

    const GroupResolver = struct {
        importer: *Importer,
        group: *Group,
        model: usize,

        fn resolver(self: *GroupResolver) gltf.Resolver {
            return .{ .ctx = self, .loadFn = load };
        }

        fn load(ctx: *anyopaque, allocator: Allocator, relative: []const u8) anyerror![]u8 {
            const self: *GroupResolver = @ptrCast(@alignCast(ctx));
            const group = self.group;
            const model_dir = std.fs.path.dirnamePosix(group.files.items[self.model].rel);
            const wanted = if (model_dir) |dir| try std.fmt.allocPrint(self.importer.scratch, "{s}/{s}", .{ dir, relative }) else relative;
            const index = group.find(wanted) orelse found: {
                // A loose model on disk reads its own files from beside it,
                // as `import_asset` does.
                const dir = group.disk_dir orelse return error.FileNotFound;
                const absolute = try std.fs.path.join(self.importer.scratch, &.{ dir, relative });
                try group.files.append(self.importer.scratch, .{ .rel = try self.importer.scratch.dupe(u8, wanted), .origin = .{ .disk = absolute } });
                break :found group.files.items.len - 1;
            };
            const bytes = try self.importer.bytesOf(&group.files.items[index]);
            const model = &group.files.items[self.model];
            try model.needs.append(self.importer.scratch, index);
            try group.files.items[index].users.append(self.importer.scratch, self.model);
            group.files.items[index].dependency = true;
            return allocator.dupe(u8, bytes);
        }
    };

    fn inspect(self: *Importer, group: *Group) Error!void {
        var index: usize = 0;
        // `files` may grow while a loose model's own files are found.
        while (index < group.files.items.len) : (index += 1) {
            const file = &group.files.items[index];
            if (!file.selected or file.skipped) continue;
            const kind = file.kind.?;
            const bytes = self.bytesOf(file) catch |err| {
                file.skipped = true;
                try self.skipReadFailure(group, file.rel, err);
                continue;
            };
            if (kind == .model) {
                var resolve = GroupResolver{ .importer = self, .group = group, .model = index };
                var model_diag = gltf.Diag{};
                var model = gltf.parse(self.scratch, bytes, resolve.resolver(), &model_diag) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        const entry = &group.files.items[index];
                        entry.skipped = true;
                        // Whatever it named stays only if someone else needs it.
                        for (entry.needs.items) |needed| removeUser(&group.files.items[needed], index);
                        entry.needs.clearRetainingCapacity();
                        try self.skip(entry.rel, "not a model the engine reads: {s}", .{model_diag.message()});
                        continue;
                    },
                };
                defer model.deinit();
                const format = import_mod.formatOf(group.files.items[index].rel) orelse .glb;
                group.files.items[index].model_info = import_mod.modelInfo(format, &model);
                try self.noteModel(group.files.items[index].rel, &model.notes);
                // The file said what a unit is: its size is no guess.
                if (group.files.items[index].made) |made| {
                    if (made.metres) group.files.items[index].model_info.?.unit_scale = 1;
                }
                continue;
            }
            var why: import_mod.Diag = .{};
            const info = import_mod.inspectDiag(self.scratch, kind, file.rel, bytes, &why) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidAsset => {
                    file.skipped = true;
                    if (why.message().len > 0)
                        try self.skip(file.rel, "{s}", .{why.message()})
                    else
                        try self.skip(file.rel, "not a {s} file the engine reads", .{@tagName(kind)});
                    continue;
                },
            };
            if (import_mod.turnNote(bytes)) |note| try self.warn("{s}: {s}", .{ file.rel, note });
            if (mip_chain.TooBig.of(info.width, info.height)) |big| try self.warn("{s}: {f}", .{ file.rel, big });
        }
    }

    pub fn skipReadFailure(self: *Importer, group: *const Group, rel: []const u8, err: ReadFailure) Error!void {
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => {
                if (self.total_read > max_kit_bytes) {
                    self.diag.set("{s}: more than {d} MB to import in one call", .{ group.label, max_kit_bytes >> 20 });
                    return error.TooLarge;
                }
                try self.skip(rel, "larger than {d} MB", .{import_mod.max_asset_bytes >> 20});
            },
            error.Unreadable => try self.skip(rel, "could not be read", .{}),
        }
    }

    // ─── 4. Where each file lands ───────────────────────────────────────

    fn plan(self: *Importer, group: *Group) Error!void {
        if (group.loose) {
            try self.planLoose(group);
            return self.claim(group);
        }
        try self.planKit(group);
        return self.claim(group);
    }

    fn planKit(self: *Importer, group: *Group) Error!void {

        // Report what is left behind: once per extension, not per file.
        var left: std.StringArrayHashMapUnmanaged(usize) = .empty;
        for (group.files.items) |file| {
            if (file.selected or file.dependency or file.used) continue;
            if (self.options.converter != null and model_convert.isCompanion(file.rel)) continue;
            if (credits_mod.isLicenseFileName(std.fs.path.basenamePosix(file.rel))) continue;
            const extension = std.fs.path.extension(file.rel);
            const entry = try left.getOrPut(self.scratch, if (extension.len > 0) extension else "(no extension)");
            if (!entry.found_existing) entry.value_ptr.* = 0;
            entry.value_ptr.* += 1;
        }
        var left_iterator = left.iterator();
        while (left_iterator.next()) |entry| {
            // `formatOf(".png")` reads a dot-file with no extension: ask about
            // a name that has one.
            const sample = try std.fmt.allocPrint(self.scratch, "file{s}", .{entry.key_ptr.*});
            const why: []const u8 = if (import_mod.formatOf(sample) != null or (self.options.converter != null and model_convert.formatOf(sample) != null)) "not among the kinds asked for" else "not a format the engine reads";
            const name = try std.fmt.allocPrint(self.scratch, "{s}: {d} *{s} file(s)", .{ group.label, entry.value_ptr.*, entry.key_ptr.* });
            try self.skip(name, "{s}", .{why});
        }

        // The folders every taken file shares come off.
        var prefix: ?[]const u8 = null;
        for (group.files.items) |file| {
            if (!(file.selected and !file.skipped) and !file.dependency) continue;
            const dir = std.fs.path.dirnamePosix(file.rel) orelse "";
            prefix = if (prefix) |seen| commonFolder(seen, dir) else dir;
        }
        const strip = prefix orelse "";

        const base = try self.kitFolderName(group);
        var attempt: u32 = 1;
        while (attempt <= import_mod.max_name_attempts) : (attempt += 1) {
            const root = if (attempt == 1)
                try std.fmt.allocPrint(self.scratch, "{s}/{s}", .{ asset_path.assets_dir, base })
            else
                try std.fmt.allocPrint(self.scratch, "{s}/{s}_{d}", .{ asset_path.assets_dir, base, attempt });
            if (try self.rootFits(group, root, strip)) {
                group.root = root;
                break;
            }
        } else {
            self.diag.set("no free folder for {s} under assets/", .{group.label});
            return error.InvalidOption;
        }
        for (group.files.items) |*file| {
            if (!(file.selected and !file.skipped) and !file.dependency) continue;
            file.destination = try destinationOf(self.scratch, group.root, file.rel, strip);
        }
    }

    /// The kit's folder under `assets/`: `into`, or its own name made safe.
    fn kitFolderName(self: *Importer, group: *const Group) Error![]const u8 {
        if (self.options.into) |into| return self.intoFolder(into);
        var buffer: [import_mod.max_name_len]u8 = undefined;
        // `sanitizeStem` drops an extension; a folder has none to drop.
        const named = try std.fmt.allocPrint(self.scratch, "{s}.x", .{group.name});
        return self.scratch.dupe(u8, import_mod.sanitizeStem(&buffer, named));
    }

    fn intoFolder(self: *Importer, into: []const u8) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var parts = std.mem.tokenizeAny(u8, into, "/\\");
        // `assets/` written in front is the same folder.
        var first = true;
        while (parts.next()) |part| {
            if (first and std.mem.eql(u8, part, asset_path.assets_dir)) {
                first = false;
                continue;
            }
            first = false;
            if (std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".")) {
                self.diag.set("into: \"{s}\" is not a folder under assets/", .{into});
                return error.InvalidOption;
            }
            var buffer: [import_mod.max_name_len]u8 = undefined;
            const named = try std.fmt.allocPrint(self.scratch, "{s}.x", .{part});
            if (out.items.len > 0) try out.append(self.scratch, '/');
            try out.appendSlice(self.scratch, import_mod.sanitizeStem(&buffer, named));
        }
        if (out.items.len == 0) {
            self.diag.set("into: \"{s}\" names no folder", .{into});
            return error.InvalidOption;
        }
        return out.items;
    }

    /// Whether every file of `group` can land under `root` without
    /// overwriting different bytes.
    fn rootFits(self: *Importer, group: *Group, root: []const u8, strip: []const u8) Error!bool {
        for (group.files.items) |*file| {
            if (!(file.selected and !file.skipped) and !file.dependency) continue;
            const destination = try destinationOf(self.scratch, root, file.rel, strip);
            const bytes = self.bytesOf(file) catch continue;
            if (try self.plannedOther(destination, bytes)) return false;
            if (!self.project.exists(destination)) continue;
            if (!try self.sameBytes(destination, bytes)) return false;
        }
        return true;
    }

    fn sameBytes(self: *Importer, rel: []const u8, bytes: []const u8) Error!bool {
        const existing = self.project.readFile(self.scratch, rel, import_mod.max_asset_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        defer self.scratch.free(existing);
        return std.mem.eql(u8, existing, bytes);
    }

    fn planLoose(self: *Importer, group: *Group) Error!void {
        const file = &group.files.items[0];
        if (!file.selected or file.skipped) {
            if (!file.selected and !file.skipped) {
                if (file.kind) |kind| {
                    try self.skip(group.label, "a {s}, not among the kinds asked for", .{@tagName(kind)});
                } else {
                    try self.skip(group.label, "not a file type the engine imports (" ++ import_mod.extensions_text ++ ")", .{});
                }
            }
            file.skipped = true;
            return;
        }
        const root = if (self.options.into) |into|
            try std.fmt.allocPrint(self.scratch, "{s}/{s}", .{ asset_path.assets_dir, try self.intoFolder(into) })
        else
            try std.fmt.allocPrint(self.scratch, "{s}/{s}", .{ asset_path.assets_dir, file.kind.?.directory() });
        group.root = root;
        // The name never overwrites: `crate.glb`, then `crate_2.glb`.
        var stem_buffer: [import_mod.max_name_len]u8 = undefined;
        var ext_buffer: [16]u8 = undefined;
        const stem = import_mod.sanitizeStem(&stem_buffer, file.rel);
        const ext = import_mod.lowerExtension(&ext_buffer, file.rel);
        // Read by `inspect`, which skipped the file if it could not be.
        const bytes = file.bytes.?;
        // The same FBX or OBJ as before: what it made then is replaced.
        if (file.made) |made| {
            if (made.id != 0) {
                if (try converted_import.findMade(self.scratch, self.project, made.id, ext)) |path| {
                    if (self.options.into == null or underFolder(path, root)) file.destination = path;
                }
            }
        }
        if (file.destination.len == 0) {
            file.destination = try self.freeName(root, stem, ext, bytes) orelse {
                file.skipped = true;
                try self.skip(group.label, "no free name for it under {s}", .{root});
                return;
            };
        }
        // A model's own files land beside it under the names it uses.
        const model_dir = std.fs.path.dirnamePosix(file.destination) orelse root;
        for (group.files.items[1..]) |*needed| {
            needed.destination = try std.fmt.allocPrint(self.scratch, "{s}/{s}", .{ model_dir, needed.rel });
        }
    }

    /// `<root>/<stem><ext>`, or the first `_2`, `_3` … that other bytes don't hold.
    fn freeName(self: *Importer, root: []const u8, stem: []const u8, ext: []const u8, bytes: []const u8) Error!?[]const u8 {
        var attempt: u32 = 1;
        while (attempt <= import_mod.max_name_attempts) : (attempt += 1) {
            const candidate = if (attempt == 1)
                try std.fmt.allocPrint(self.scratch, "{s}/{s}{s}", .{ root, stem, ext })
            else
                try std.fmt.allocPrint(self.scratch, "{s}/{s}_{d}{s}", .{ root, stem, attempt, ext });
            if (try self.plannedOther(candidate, bytes)) continue;
            if (!self.project.exists(candidate) or try self.sameBytes(candidate, bytes)) return candidate;
        }
        return null;
    }

    // ─── 5. Writing ─────────────────────────────────────────────────────

    fn place(self: *Importer, group: *Group) Error!void {
        // Models and the other taken files first, so a file only a
        // deduplicated model needs is known not to be needed.
        for (group.files.items, 0..) |*file, index| {
            if (!file.selected or file.skipped or file.dependency) continue;
            try self.placeTaken(group, index);
        }
        for (group.files.items) |*file| {
            if (!file.dependency or file.skipped) continue;
            if (file.needed) {
                try self.placeNeeded(file);
                continue;
            }
            // No model written this time needs it. Already where its model
            // looks (the same kit again): reported as there.
            if (file.destination.len > 0 and self.project.exists(file.destination) and try self.sameBytes(file.destination, file.bytes.?)) {
                try self.recordPlaced(file, file.destination, true);
            } else if (file.selected) {
                // A texture that is also taken on its own: placed as taken.
                try self.placeOwn(file);
            } else {
                try self.skip(file.rel, "every model that names it was already in the project", .{});
            }
        }
    }

    fn placeTaken(self: *Importer, group: *Group, index: usize) Error!void {
        const file = &group.files.items[index];
        const bytes = file.bytes.?;
        if (try self.content.find(self, bytes, file.destination)) |existing| {
            try self.recordPlaced(file, existing, true);
            return;
        }
        try self.write(file.destination, bytes);
        try self.content.add(self, file.destination, bytes);
        if (file.kind == .model) {
            for (file.needs.items) |needed| group.files.items[needed].needed = true;
        }
        try self.recordPlaced(file, file.destination, false);
    }

    /// A texture a model also names, when no written model needs it: placed
    /// as any other taken file, deduplicated like one.
    fn placeOwn(self: *Importer, file: *KitFile) Error!void {
        const bytes = file.bytes.?;
        if (try self.content.find(self, bytes, file.destination)) |existing| {
            try self.recordPlaced(file, existing, true);
            return;
        }
        try self.write(file.destination, bytes);
        try self.content.add(self, file.destination, bytes);
        try self.recordPlaced(file, file.destination, false);
    }

    /// A file a written model names: at its own relative path, always — a
    /// copy elsewhere would not be where the model looks.
    fn placeNeeded(self: *Importer, file: *KitFile) Error!void {
        const bytes = file.bytes.?;
        if (self.project.exists(file.destination)) {
            if (try self.sameBytes(file.destination, bytes)) {
                try self.recordPlaced(file, file.destination, true);
            } else {
                // Only a loose model meets this (a kit folder that would
                // overwrite moved to `_2`): the file beside it stays.
                try self.warn("{s} already exists with different bytes; the model will wear the one already there", .{file.destination});
            }
            return;
        }
        try self.write(file.destination, bytes);
        try self.content.add(self, file.destination, bytes);
        try self.recordPlaced(file, file.destination, false);
    }

    fn write(self: *Importer, rel: []const u8, bytes: []const u8) Error!void {
        self.project.writeFile(rel, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadOnlyProject => return error.ReadOnlyProject,
            else => {
                self.diag.set("cannot write {s} ({s})", .{ rel, @errorName(err) });
                return error.SourceUnreadable;
            },
        };
    }

    fn recordPlaced(self: *Importer, file: *KitFile, path: []const u8, deduplicated: bool) Error!void {
        var placed = Placed{
            .path = try self.out.dupe(u8, path),
            .kind = if (file.selected) file.kind else import_mod.classify(file.rel),
            .bytes = file.bytes.?.len,
            .deduplicated = deduplicated,
            .dependency = file.dependency and !file.selected,
        };
        if (file.kind == .model and file.selected) {
            if (file.model_info) |info| try self.sizeModel(&placed, info, file.made);
        }
        if (file.converted_here) {
            // The path was there; what it holds is new, and its settings stay.
            placed.deduplicated = false;
            placed.replaced = true;
        }
        if (!deduplicated and file.selected and file.kind == .texture and !file.dependency) try self.detectSheet(placed.path, file.bytes.?);
        if (path.len > max_component_path and placed.kind != null and placed.kind != .font) {
            try self.warn("{s} is {d} bytes long; a component names at most {d}, so use `into` for a shorter folder", .{ path, path.len, max_component_path });
        }
        try self.placed.append(self.out, placed);
    }

    /// The scale a written model's sidecar gets, and the size it then loads at.
    fn sizeModel(self: *Importer, placed: *Placed, info: import_mod.Info, made: ?kit_models.Made) Error!void {
        if (placed.deduplicated) {
            // The file was already here: measured as it loads, sidecar and all.
            const loaded = info.withImport(import_settings.read(self.scratch, self.project, placed.path).modelImport());
            placed.size = loaded.extent();
            return;
        }
        var settings = import_settings.Settings{};
        if (made) |from| {
            const before = import_settings.read(self.scratch, self.project, placed.path);
            placed.replaced = from.id != 0 and before.source_id == from.id;
            if (placed.replaced) settings = before;
            settings.source = .of(from.source);
            settings.source_id = from.id;
        }
        // What it was given before stays: its size is the project's business.
        var scale: f32 = if (placed.replaced) settings.scale else info.unit_scale;
        if (self.options.fit_height) |height| {
            const tall = info.extent()[1];
            if (tall > 0 and std.math.isFinite(tall)) {
                scale = height / tall;
            } else {
                try self.warn("{s} has no height to fit to {d} m; left as it is", .{ placed.path, height });
            }
        }
        const sized = scale != 1 and std.math.isFinite(scale) and scale > 0;
        if (sized) settings.scale = scale;
        if (sized or made != null) {
            import_settings.write(self.scratch, self.project, placed.path, settings) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ReadOnlyProject => return error.ReadOnlyProject,
                else => {
                    try self.warn("{s}: import settings not written ({s})", .{ placed.path, @errorName(err) });
                    scale = 1;
                    settings.scale = 1;
                },
            };
            placed.scale = scale;
            if (placed.replaced) try self.warn("{s} is replaced by what the new {s} makes; its import settings stay, and so does everything that uses it", .{ placed.path, made.?.source });
            if (scale == 1) {
                // Only where it came from was written.
            } else if (self.options.fit_height) |height| {
                try self.warn("{s} measures {d:.2} units tall; its import settings scale it by {d} so it stands {d:.2} m", .{ placed.path, info.extent()[1], scale, height });
            } else if (!placed.replaced) {
                try self.warn("{s} measures {d:.0} units across, so it was read as {s}; its import settings scale it by {d}", .{ placed.path, info.largestExtent(), import_mod.unitNameFor(scale), scale });
            }
        }
        placed.size = info.withImport(settings.modelImport()).extent();
    }

    fn detectSheet(self: *Importer, path: []const u8, bytes: []const u8) Error!void {
        var image = picture.decode(self.scratch, bytes) catch return;
        defer image.deinit(self.scratch);
        const grid = import_settings.detectGrid(&image) orelse return;
        import_settings.write(self.scratch, self.project, path, .{ .sprite_sheet = .{ .grid = grid }, .mipmaps = false }) catch return;
        try self.warn("{s}: detected a {d}x{d} sprite sheet; mipmaps are off for it", .{ path, grid.columns, grid.rows });
    }

    // ─── 6. A kit's licence, and where a credit goes ────────────────────

    fn finishGroup(self: *Importer, group: *Group) Error!void {
        // A loose file's credit is its own (`credit_paths`, below).
        if (group.loose or group.root.len == 0) return;
        const landed_inside = for (self.placed.items) |placed| {
            if (underFolder(placed.path, group.root)) break true;
        } else false;
        if (!landed_inside) return;
        const folder = try self.out.dupe(u8, group.root);
        try self.folders.append(self.out, folder);
        const record = try std.fmt.allocPrint(self.out, "{s}/", .{group.root});
        try self.credit_paths.append(self.out, record);

        // The shallowest licence file that names exactly one licence.
        var best: ?*KitFile = null;
        for (group.files.items) |*file| {
            if (!credits_mod.isLicenseFileName(std.fs.path.basenamePosix(file.rel))) continue;
            if (best) |seen| {
                if (std.mem.count(u8, file.rel, "/") >= std.mem.count(u8, seen.rel, "/")) continue;
            }
            best = file;
        }
        const license_file = best orelse return;
        const text = self.bytesOf(license_file) catch return;
        const license = credits_mod.detectLicense(text[0..@min(text.len, 64 * 1024)]) orelse {
            try self.warn("{s}: {s} names no one licence zigame can read; record it with `credit`", .{ group.label, license_file.rel });
            return;
        };
        try self.detected.append(self.out, .{
            .folder = record,
            .license = license.id,
            .file = try self.out.dupe(u8, license_file.rel),
        });
    }
};

/// What the project already holds, by content: built once per call from a
/// walk of `assets/`, hashed lazily (only files of a size some import has),
/// and kept current as the call writes.
const ContentIndex = struct {
    /// size -> project-relative paths of that size.
    by_size: std.AutoHashMapUnmanaged(u64, std.ArrayList([]const u8)) = .empty,
    digests: std.StringHashMapUnmanaged([Sha256.digest_length]u8) = .empty,
    built: bool = false,

    fn build(self: *ContentIndex, importer: *Importer) Error!void {
        self.built = true;
        var names: std.ArrayList([]u8) = .empty;
        try @import("usage.zig").listFiles(importer.scratch, importer.project, asset_path.assets_dir, "", &names);
        for (names.items) |name| {
            if (import_settings.isSidecar(name)) continue;
            const absolute = importer.project.resolve(importer.scratch, name) catch continue;
            const stat = std.Io.Dir.cwd().statFile(blocking_io.io(), absolute, .{}) catch continue;
            try self.addPath(importer, name, stat.size);
        }
    }

    fn addPath(self: *ContentIndex, importer: *Importer, path: []const u8, size: u64) Error!void {
        const entry = try self.by_size.getOrPut(importer.scratch, size);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(importer.scratch, path);
    }

    /// Where the project already holds `bytes`: `preferred` when it is there,
    /// else the first other copy. Null when nowhere.
    fn find(self: *ContentIndex, importer: *Importer, bytes: []const u8, preferred: []const u8) Error!?[]const u8 {
        if (!self.built) try self.build(importer);
        const candidates = self.by_size.get(bytes.len) orelse return null;
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(bytes, &digest, .{});
        var found: ?[]const u8 = null;
        for (candidates.items) |path| {
            const other = try self.digestOf(importer, path) orelse continue;
            if (!std.mem.eql(u8, &digest, &other)) continue;
            if (std.mem.eql(u8, path, preferred)) return path;
            if (found == null) found = path;
        }
        return found;
    }

    fn digestOf(self: *ContentIndex, importer: *Importer, path: []const u8) Error!?[Sha256.digest_length]u8 {
        if (self.digests.get(path)) |known| return known;
        const contents = importer.project.readFile(importer.scratch, path, import_mod.max_asset_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        defer importer.scratch.free(contents);
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(contents, &digest, .{});
        try self.digests.put(importer.scratch, path, digest);
        return digest;
    }

    fn add(self: *ContentIndex, importer: *Importer, path: []const u8, bytes: []const u8) Error!void {
        if (!self.built) try self.build(importer);
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(bytes, &digest, .{});
        const owned = try importer.scratch.dupe(u8, path);
        try self.digests.put(importer.scratch, owned, digest);
        try self.addPath(importer, owned, bytes.len);
    }
};

/// Import every source into `project`. Per-file problems are in the report's
/// `skipped`; an error is a whole source refused (`diag` says which and why).
pub fn importKit(
    allocator: Allocator,
    project: *const project_mod.Project,
    sources: []const Source,
    options: Options,
    diag: *Diag,
) Error!Report {
    var report = Report{ .arena = .init(allocator) };
    errdefer report.arena.deinit();
    var scratch_arena = std.heap.ArenaAllocator.init(allocator);
    defer scratch_arena.deinit();

    if (options.fit_height) |height| {
        if (!(height > 0) or !std.math.isFinite(height)) {
            diag.set("fit_height must be a positive number of metres", .{});
            return error.InvalidOption;
        }
    }
    var importer = Importer{
        .out = report.arena.allocator(),
        .scratch = scratch_arena.allocator(),
        .project = project,
        .options = options,
        .diag = diag,
        .content = .{},
    };
    if (sources.len == 0) {
        diag.set("no file, folder or archive given", .{});
        return error.SourceUnreadable;
    }
    for (sources) |source| try importer.addSource(source);
    for (importer.groups.items) |*group| try importer.select(group);
    for (importer.groups.items) |*group| try kit_models.convertGroup(&importer, group);
    for (importer.groups.items) |*group| try importer.inspect(group);
    try importer.warnModelNotes();
    for (importer.groups.items) |*group| try importer.plan(group);
    try checkCollisions(&importer);
    for (importer.groups.items) |*group| try importer.place(group);
    for (importer.groups.items) |*group| try importer.finishGroup(group);

    // A file that landed outside every kit folder carries its own credit.
    for (importer.placed.items) |placed| {
        var inside = false;
        for (importer.folders.items) |folder| {
            if (std.mem.startsWith(u8, placed.path, folder) and placed.path.len > folder.len and placed.path[folder.len] == '/') inside = true;
        }
        if (!inside and !placed.dependency) try importer.credit_paths.append(importer.out, placed.path);
    }
    var models: usize = 0;
    for (importer.placed.items) |placed| {
        if (placed.kind == .model and !placed.deduplicated) models += 1;
    }
    if (options.fit_height != null and models > 1) {
        try importer.warn("fit_height stood all {d} models the same height", .{models});
    }

    report.folders = importer.folders.items;
    report.placed = importer.placed.items;
    report.skipped = importer.skipped.items;
    report.warnings = importer.warnings.items;
    report.detected = importer.detected.items;
    report.credit_paths = importer.credit_paths.items;
    return report;
}

/// Two files of one call landing on one path — two sources with a file of the
/// same name, or a kit whose names differ only in case (one file on Windows
/// and macOS) — keep the first; the later one is skipped with the reason.
fn checkCollisions(importer: *Importer) Error!void {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (importer.groups.items) |*group| {
        for (group.files.items) |*file| {
            if (file.destination.len == 0 or file.skipped) continue;
            if (!(file.selected or file.dependency)) continue;
            const key = try std.ascii.allocLowerString(importer.scratch, file.destination);
            const entry = try seen.getOrPut(importer.scratch, key);
            if (!entry.found_existing) continue;
            // The same model's own file named twice is one file, not a clash.
            if (file.dependency and !file.selected) continue;
            file.skipped = true;
            try importer.skip(file.rel, "{s} is already taken by another file of this import", .{file.destination});
        }
    }
}

fn isZipName(name: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(name, ".zip");
}

/// macOS resource forks, `.DS_Store`, `.git` and the like: never a kit's file.
fn hiddenPath(rel: []const u8) bool {
    var parts = std.mem.splitScalar(u8, rel, '/');
    while (parts.next()) |part| {
        if (part.len > 0 and part[0] == '.') return true;
        if (std.mem.eql(u8, part, "__MACOSX")) return true;
    }
    return false;
}

fn sortFiles(files: []KitFile) void {
    std.mem.sort(KitFile, files, {}, struct {
        fn lessThan(_: void, left: KitFile, right: KitFile) bool {
            return std.mem.lessThan(u8, left.rel, right.rel);
        }
    }.lessThan);
}

fn removeUser(file: *KitFile, model: usize) void {
    for (file.users.items, 0..) |user, index| {
        if (user == model) {
            _ = file.users.swapRemove(index);
            break;
        }
    }
    if (file.users.items.len == 0) file.dependency = false;
}

/// `within` as a `/`-separated folder with no `..`.
fn normalizeWithin(buffer: []u8, text: []const u8, diag: *Diag) Error![]const u8 {
    var length: usize = 0;
    var parts = std.mem.tokenizeAny(u8, text, "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".")) {
            diag.set("within: \"{s}\" is not a folder inside the kit", .{text});
            return error.InvalidOption;
        }
        const needed = part.len + @intFromBool(length > 0);
        if (length + needed > buffer.len) {
            diag.set("within: \"{s}\" is too long", .{text});
            return error.InvalidOption;
        }
        if (length > 0) {
            buffer[length] = '/';
            length += 1;
        }
        @memcpy(buffer[length..][0..part.len], part);
        length += part.len;
    }
    return buffer[0..length];
}

/// Whether `rel` lies under `folder` ("" is everything).
fn underFolder(rel: []const u8, folder: []const u8) bool {
    if (folder.len == 0) return true;
    return rel.len > folder.len and std.mem.startsWith(u8, rel, folder) and rel[folder.len] == '/';
}

/// The deepest folder both `left` and `right` lie under, segment by segment.
fn commonFolder(left: []const u8, right: []const u8) []const u8 {
    var end: usize = 0;
    var at: usize = 0;
    while (at < left.len and at < right.len and left[at] == right[at]) : (at += 1) {
        if (left[at] == '/') end = at;
    }
    // The whole of the shorter one, when it ends on a folder boundary.
    if (at == left.len and (at == right.len or right[at] == '/')) return left;
    if (at == right.len and (at == left.len or left[at] == '/')) return right;
    return left[0..end];
}

/// `root/` + `rel` with `strip` (a folder `rel` lies under) taken off.
fn destinationOf(allocator: Allocator, root: []const u8, rel: []const u8, strip: []const u8) error{OutOfMemory}![]const u8 {
    const inner = if (strip.len > 0 and underFolder(rel, strip)) rel[strip.len + 1 ..] else rel;
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ root, inner });
}

test {
    _ = kit_models;
    _ = @import("import_kit_tests.zig");
}
