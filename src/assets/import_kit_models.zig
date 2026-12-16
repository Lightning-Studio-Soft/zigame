//! **The models of a kit the engine doesn't read as they are**: FBX, OBJ and
//! packed glTF (docs/ASSETS.md → "FBX and OBJ", "Compressed models"). Each is
//! turned into a `.glb` before the kit is looked at, so the rest of the import
//! (`import_kit.zig`) sees a model like any other with its pictures beside it:
//! sized, placed, deduplicated and credited the same way.
const std = @import("std");
const gltf = @import("gltf.zig");
const import_mod = @import("import.zig");
const kit = @import("import_kit.zig");
const model_convert = @import("model_convert.zig");
const converted_import = @import("converted_import.zig");
const packed_models = @import("compressed/at_import.zig");

const Allocator = std.mem.Allocator;
const Importer = kit.Importer;
const Group = kit.Group;
const KitFile = kit.KitFile;

/// What a `.glb` was before.
pub const Made = struct {
    /// The original's file name, for the sidecar.
    source: []const u8,
    /// `converted_import.idOf` a loose file on disk; 0 for a kit's, which has
    /// no path of its own to find it by.
    id: u64,
    /// The file said what a unit is: its size is not guessed.
    metres: bool,
};

/// The most different notes one call passes on from its conversions.
const max_notes = 24;

/// Turn every taken FBX, OBJ and packed glTF of `group` into a `.glb`.
pub fn convertGroup(importer: *Importer, group: *Group) kit.Error!void {
    const converter = importer.options.converter;
    if (converter != null) try skipTwins(importer, group);
    var notes: Notes = .{};
    var index: usize = 0;
    // `files` grows with the pictures the models share.
    const count = group.files.items.len;
    while (index < count) : (index += 1) {
        const file = &group.files.items[index];
        if (!file.selected or file.skipped) continue;
        const format = model_convert.formatOf(file.rel);
        if (if (format == null) file.kind != .model else converter == null) continue;
        const original = file.rel;
        const bytes = importer.bytesOf(file) catch |err| {
            file.skipped = true;
            try importer.skipReadFailure(group, original, err);
            continue;
        };

        // A kit of 300 models must not hold the working memory of them all.
        var work = std.heap.ArenaAllocator.init(importer.scratch);
        defer work.deinit();
        var beside = Beside{ .importer = importer, .group = group, .folder = std.fs.path.dirnamePosix(original) orelse "" };
        var on_disk = model_convert.DiskFiles{ .dir = group.disk_dir orelse "" };
        const files: ?model_convert.Files = if (!group.loose) beside.files() else if (group.disk_dir != null) on_disk.files() else null;
        var diag = gltf.Diag{};
        const name = std.fs.path.basenamePosix(original);
        const request: ?model_convert.Request = if (format) |from| .{ .name = name, .format = from, .bytes = bytes, .files = files } else null;
        const result = plainGlb(work.allocator(), converter, request, bytes, files, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidModel => {
                group.files.items[index].skipped = true;
                try importer.skip(original, "it can't be read: {s}", .{diag.message()});
                continue;
            },
        } orelse continue;
        if (format == null) try notes.add(importer.scratch, name, result.said);
        if (format == null and try convertInPlace(importer, &group.files.items[index], result.glb)) continue;

        const made = &group.files.items[index];
        made.made = .{
            .source = name,
            .id = if (group.loose and made.origin == .disk) try converted_import.idOf(importer.scratch, made.origin.disk) else 0,
            .metres = result.metres,
        };
        const glb = try importer.scratch.dupe(u8, result.glb);
        made.rel = try std.fmt.allocPrint(importer.scratch, "{s}.glb", .{withoutExtension(original)});
        made.origin = .{ .memory = glb };
        made.bytes = glb;
        for (result.warnings) |line| try notes.add(importer.scratch, name, line);
        if (format == null) continue;
        notes.converted += 1;
        notes.last = name;
    }
    try notes.say(importer);
}

/// The model as a `.glb`, or null when it is a glTF the engine reads as it is.
fn plainGlb(arena: Allocator, converter: ?model_convert.Converter, request: ?model_convert.Request, bytes: []const u8, files: ?model_convert.Files, diag: *gltf.Diag) model_convert.Error!?model_convert.Result {
    if (request) |other| return try converter.?(arena, &other, diag);
    return packed_models.plain(arena, bytes, files, diag);
}

/// A packed model that is in the project already is converted where it is.
fn convertInPlace(importer: *Importer, file: *KitFile, glb: []const u8) kit.Error!bool {
    if (file.origin != .disk) return false;
    const path = try packed_models.within(importer.scratch, importer.project, file.origin.disk) orelse return false;
    packed_models.replace(importer.scratch, importer.project, path, glb) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadOnlyProject => return error.ReadOnlyProject,
        error.WriteFailed => {
            importer.diag.set("cannot write {s}", .{path});
            return error.SourceUnreadable;
        },
    };
    file.bytes = null;
    file.destination = path;
    file.converted_here = true;
    return true;
}

/// What the conversions said, each thing once: forty models that all leave the
/// same normal map out are one line, not forty.
const Notes = struct {
    lines: std.StringArrayHashMapUnmanaged(struct { first: []const u8, count: usize }) = .empty,
    converted: usize = 0,
    last: []const u8 = "",

    fn add(self: *Notes, scratch: Allocator, model: []const u8, line: []const u8) error{OutOfMemory}!void {
        if (self.lines.getPtr(line)) |known| {
            known.count += 1;
            return;
        }
        try self.lines.put(scratch, try scratch.dupe(u8, line), .{ .first = model, .count = 1 });
    }

    fn say(self: *const Notes, importer: *Importer) error{OutOfMemory}!void {
        if (self.converted == 1) {
            try importer.warn("{s} was converted to .glb, which is what the project keeps", .{self.last});
        } else if (self.converted > 1) {
            try importer.warn("{d} models were converted to .glb, which is what the project keeps", .{self.converted});
        }
        for (self.lines.keys(), self.lines.values(), 0..) |line, seen, index| {
            if (index == max_notes) return importer.warn("and {d} more notes about the converted models", .{self.lines.count() - max_notes});
            if (seen.count == 1) {
                try importer.warn("{s}: {s}", .{ seen.first, line });
            } else {
                try importer.warn("{s} and {d} more: {s}", .{ seen.first, seen.count - 1, line });
            }
        }
    }
};

// ─── The same model in two formats ──────────────────────────────────────────

/// Kits ship one model three times (`FBX/crate.fbx`, `OBJ/crate.obj`,
/// `GLB/crate.glb`): the best is taken, and the others said once.
fn skipTwins(importer: *Importer, group: *Group) kit.Error!void {
    var best: std.StringHashMapUnmanaged(u8) = .empty;
    for (group.files.items) |*file| {
        if (!file.selected) continue;
        const rank = rankOf(file.rel) orelse continue;
        const entry = try best.getOrPut(importer.scratch, try twinKey(importer.scratch, file.rel));
        if (!entry.found_existing or rank < entry.value_ptr.*) entry.value_ptr.* = rank;
    }
    var left: [3][3]usize = @splat(@splat(0));
    for (group.files.items) |*file| {
        if (!file.selected) continue;
        const rank = rankOf(file.rel) orelse continue;
        const taken = best.get(try twinKey(importer.scratch, file.rel)).?;
        // Two a program reads itself (`.glb` and `.gltf`) are both taken, as ever.
        if (taken >= rank or rank == 0) continue;
        file.selected = false;
        file.used = true;
        left[rank][taken] += 1;
    }
    const names = [_][]const u8{ ".glb", ".fbx", ".obj" };
    for (left, names) |row, name| {
        for (row, names) |number, better| {
            if (number == 0) continue;
            const what = try std.fmt.allocPrint(importer.scratch, "{s}: {d} *{s} file(s)", .{ group.label, number, name });
            try importer.skip(what, "the kit has the same models as {s}, which say more", .{better});
        }
    }
}

fn rankOf(rel: []const u8) ?u8 {
    if (model_convert.formatOf(rel)) |format| return switch (format) {
        .fbx => 1,
        .obj => 2,
    };
    return if (import_mod.classify(rel) == .model) 0 else null;
}

/// `rel` without what says the format: its extension, and each folder named
/// after one (`Models/FBX format/`).
fn twinKey(scratch: Allocator, rel: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const dir = std.fs.path.dirnamePosix(rel) orelse "";
    var parts = std.mem.tokenizeScalar(u8, dir, '/');
    while (parts.next()) |part| {
        try out.appendSlice(scratch, if (namesFormat(part)) "*" else part);
        try out.append(scratch, '/');
    }
    try out.appendSlice(scratch, withoutExtension(std.fs.path.basenamePosix(rel)));
    for (out.items) |*byte| byte.* = std.ascii.toLower(byte.*);
    return out.items;
}

fn namesFormat(folder: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, folder, " _-.()[]");
    while (words.next()) |word| {
        for ([_][]const u8{ "fbx", "obj", "glb", "gltf", "gltf2", "blend", "blends", "dae" }) |known| {
            if (std.ascii.eqlIgnoreCase(word, known)) return true;
        }
    }
    return false;
}

// ─── The files of a kit ─────────────────────────────────────────────────────

/// A kit's files as a model in `folder` sees them.
const Beside = struct {
    importer: *Importer,
    group: *Group,
    /// The model's own folder inside the kit, "" for the top.
    folder: []const u8,

    fn files(self: *Beside) model_convert.Files {
        return .{ .ctx = self, .loadFn = load, .searchFn = search, .shareFn = share };
    }

    fn inFolder(self: *const Beside, path: []const u8) error{OutOfMemory}![]const u8 {
        if (self.folder.len == 0) return path;
        return std.fmt.allocPrint(self.importer.scratch, "{s}/{s}", .{ self.folder, path });
    }

    fn take(self: *Beside, arena: Allocator, index: usize) anyerror![]u8 {
        const file = &self.group.files.items[index];
        const bytes = try self.importer.bytesOf(file);
        file.used = true;
        return arena.dupe(u8, bytes);
    }

    /// A model made on Windows names `Wood.PNG` for a file called `wood.png`.
    fn load(ctx: *anyopaque, arena: Allocator, path: []const u8) anyerror![]u8 {
        const self: *Beside = @ptrCast(@alignCast(ctx));
        const wanted = try self.inFolder(path);
        if (self.group.find(wanted)) |index| return self.take(arena, index);
        for (self.group.files.items, 0..) |file, index| {
            if (std.ascii.eqlIgnoreCase(file.rel, wanted)) return self.take(arena, index);
        }
        return error.FileNotFound;
    }

    /// The file called `name` anywhere in the kit: the one that shares the most
    /// folders with the model, since a kit may hold a `wood.png` per theme.
    fn search(ctx: *anyopaque, arena: Allocator, name: []const u8) anyerror!?[]u8 {
        const self: *Beside = @ptrCast(@alignCast(ctx));
        var best: ?usize = null;
        var shared: usize = 0;
        for (self.group.files.items, 0..) |file, index| {
            if (!std.ascii.eqlIgnoreCase(std.fs.path.basenamePosix(file.rel), name)) continue;
            const common = std.mem.indexOfDiff(u8, file.rel, self.folder) orelse self.folder.len;
            if (best != null and common <= shared) continue;
            best = index;
            shared = common;
        }
        return try self.take(arena, best orelse return null);
    }

    /// Keep a picture beside the model, once for all the models that wear it.
    fn share(ctx: *anyopaque, arena: Allocator, path: []const u8, bytes: []const u8) anyerror!?[]const u8 {
        const self: *Beside = @ptrCast(@alignCast(ctx));
        const extension = std.fs.path.extension(path);
        var attempt: u32 = 1;
        while (attempt <= import_mod.max_name_attempts) : (attempt += 1) {
            const name = if (attempt == 1) try arena.dupe(u8, path) else try std.fmt.allocPrint(arena, "{s}_{d}{s}", .{ path[0 .. path.len - extension.len], attempt, extension });
            const rel = try self.inFolder(name);
            if (self.group.find(rel)) |index| {
                const there = self.importer.bytesOf(&self.group.files.items[index]) catch continue;
                if (std.mem.eql(u8, there, bytes)) return name;
                continue;
            }
            const kept = try self.importer.scratch.dupe(u8, bytes);
            try self.group.files.append(self.importer.scratch, .{
                .rel = try self.importer.scratch.dupe(u8, rel),
                .origin = .{ .memory = kept },
                .bytes = kept,
                .used = true,
            });
            return name;
        }
        return null;
    }
};

fn withoutExtension(path: []const u8) []const u8 {
    return path[0 .. path.len - std.fs.path.extension(path).len];
}

test "twinKey: the same model in a folder per format is one model" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const block = try twinKey(scratch, "Models/GLB format/Block.glb");
    for ([_][]const u8{ "Models/FBX format/block.fbx", "Models/obj/block.obj", "models/glTF-Embedded/block.gltf" }) |other| {
        try std.testing.expectEqualStrings(block, try twinKey(scratch, other));
    }
    for ([_][]const u8{ "Models/FBX format/crate.fbx", "Props/FBX/block.fbx", "Models/objects/block.obj" }) |other| {
        try std.testing.expect(!std.mem.eql(u8, block, try twinKey(scratch, other)));
    }
}
