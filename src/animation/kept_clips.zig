//! **Clips the files beside a model give it**: the poses of
//! `assets/hero.glb.poses.json` (docs/RENDERING.md → "Poses kept as a file",
//! `pose_file.zig`), and the clips of other models that
//! `assets/hero.glb.clips.json` says it borrows ("Clips from another model",
//! `clip_file.zig`). Every loader that reads a model for its clips calls
//! `addTo` once the import settings are applied, so the renderer, the
//! simulation, `zigame check` and a packaged game all see the same list.
//!
//! A broken file gives nothing and is warned about: a typo in it never keeps a
//! character from appearing.
const std = @import("std");
const builtin = @import("builtin");
const asset_path = @import("../assets/asset_path.zig");
const cooked = @import("../assets/cooked.zig");
const gltf = @import("../assets/gltf.zig");
const import_settings = @import("../assets/import_settings.zig");
const blocking_io = @import("../util/blocking_io.zig");
const clip_file = @import("clip_file.zig");
const pose_file = @import("pose_file.zig");
const log = @import("../util/log.zig").scoped(.animation);

const Allocator = std.mem.Allocator;

/// Where the files are read from.
pub const Files = struct {
    ctx: ?*const anyopaque = null,
    /// The bytes at an absolute path, in `allocator`; null when there are none.
    readFn: *const fn (ctx: ?*const anyopaque, allocator: Allocator, path: []const u8, limit: usize) ?[]u8 = readDisk,

    /// The disk.
    pub const disk: Files = .{};

    fn read(self: Files, allocator: Allocator, path: []const u8, limit: usize) ?[]u8 {
        return self.readFn(self.ctx, allocator, path, limit);
    }

    fn readDisk(ctx: ?*const anyopaque, allocator: Allocator, path: []const u8, limit: usize) ?[]u8 {
        _ = ctx;
        return std.Io.Dir.cwd().readFileAlloc(blocking_io.io(), path, allocator, .limited(limit)) catch null;
    }
};

/// The model `path` holds clips for, or null when it is no such file. Whoever
/// kept that model loads it again when `path` changes, and when one of its
/// `gltf.Model.lenders` does.
pub fn modelOf(path: []const u8) ?[]const u8 {
    return pose_file.modelOf(path) orelse clip_file.modelOf(path);
}

/// Whether `model` borrows clips from the model at `path` in the project.
pub fn borrowsFrom(model: *const gltf.Model, path: []const u8) bool {
    for (model.lenders) |lender| {
        var buffer: [asset_path.max_path_len]u8 = undefined;
        if (std.mem.eql(u8, asset_path.normalize(&buffer, lender) orelse continue, path)) return true;
    }
    return false;
}

/// Give `model`, read from `absolute` and with its import settings applied, the
/// clips the files beside it hold. `shown` is its path from the project's root:
/// what a warning calls it, and how the models it borrows from are found.
pub fn addTo(files: Files, allocator: Allocator, absolute: []const u8, shown: []const u8, model: *gltf.Model) error{OutOfMemory}!void {
    // Only a skin has bones to pose.
    if (model.skins.len == 0) return;
    try addPoses(files, allocator, absolute, shown, model);
    try addBorrowed(files, allocator, absolute, shown, model);
}

/// The half of `addTo` that is about the poses beside it.
pub fn addPoses(files: Files, allocator: Allocator, absolute: []const u8, shown: []const u8, model: *gltf.Model) error{OutOfMemory}!void {
    const bytes = (try readBeside(files, allocator, absolute, pose_file.suffix, pose_file.max_bytes)) orelse return;
    defer allocator.free(bytes);
    var problem: pose_file.Problem = .{};
    var file = pose_file.parse(allocator, bytes, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => {
            log.warn("{s}{s}: {s}{s}{s}; it is played without its poses", .{ shown, pose_file.suffix, problem.where(), if (problem.where().len > 0) ": " else "", problem.what });
            return;
        },
    };
    defer file.deinit();
    try pose_file.addTo(model, &file);
}

fn addBorrowed(files: Files, allocator: Allocator, absolute: []const u8, shown: []const u8, model: *gltf.Model) error{OutOfMemory}!void {
    const bytes = (try readBeside(files, allocator, absolute, clip_file.suffix, clip_file.max_bytes)) orelse return;
    defer allocator.free(bytes);
    var problem: clip_file.Problem = .{};
    var file = clip_file.parse(allocator, bytes, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => {
            log.warn("{s}{s}: {s}{s}{s}; it borrows no clips", .{ shown, clip_file.suffix, problem.where(), if (problem.where().len > 0) ": " else "", problem.what });
            return;
        },
    };
    defer file.deinit();
    // Named even when they are not there: putting one there gives the clips.
    const keep = model.arena.allocator();
    const lenders = try keep.alloc([]const u8, file.lenders.len);
    for (lenders, file.lenders) |*slot, *lender| slot.* = try keep.dupe(u8, lender.file);
    model.lenders = lenders;
    const root = cooked.Store.rootOf(shown, absolute, builtin.os.tag == .windows) orelse return;
    for (file.lenders) |*lender| if (try borrow(files, allocator, root, model, lender, null)) |refused| {
        log.warn("{s}{s}: \"{s}\": {s}; none of its clips are borrowed", .{ shown, clip_file.suffix, lender.file, refused.words() });
    };
}

/// Why nothing is borrowed from a model.
pub const Refused = enum {
    missing,
    broken,
    no_skeleton,
    nothing_alike,

    pub fn words(self: Refused) []const u8 {
        return switch (self) {
            .missing => "there is no such model",
            .broken => "it can't be read",
            .no_skeleton => "it has no skeleton to take clips from",
            .nothing_alike => "the two skeletons have nothing alike",
        };
    }
};

/// Give `model` the clips `lender` says, of the model it names under `root`.
/// `told`, when given, gets a line on each.
pub fn borrow(files: Files, allocator: Allocator, root: []const u8, model: *gltf.Model, lender: *const clip_file.Lender, told: ?*std.ArrayList(clip_file.Lent)) error{OutOfMemory}!?Refused {
    var other = switch (try lent(files, allocator, root, lender.file)) {
        .model => |found| found,
        .refused => |refused| return refused,
    };
    defer other.deinit();
    clip_file.borrow(allocator, model, &other, lender, told) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoSkeleton => .no_skeleton,
        error.NothingAlike => .nothing_alike,
    };
    return null;
}

/// A model as the one that borrows from it sees it: its own clips only.
pub const Other = union(enum) { model: gltf.Model, refused: Refused };

/// Read the model at `path` under `root`, its import settings applied.
pub fn lent(files: Files, allocator: Allocator, root: []const u8, path: []const u8) error{OutOfMemory}!Other {
    var buffer: [asset_path.max_path_len]u8 = undefined;
    const canonical = asset_path.normalize(&buffer, path) orelse return .{ .refused = .missing };
    const absolute = (try asset_path.joinUnder(allocator, root, canonical)) orelse return .{ .refused = .missing };
    defer allocator.free(absolute);
    const bytes = files.read(allocator, absolute, gltf.max_file_bytes) orelse return .{ .refused = .missing };
    defer allocator.free(bytes);
    var beside = Beside{ .files = files, .folder = std.fs.path.dirname(absolute) orelse "." };
    var model = gltf.parse(allocator, bytes, beside.resolver(), null) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .refused = .broken };
    };
    errdefer model.deinit();
    model.applyImport((try settingsOf(files, allocator, absolute)).modelImport()) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        model.deinit();
        return .{ .refused = .broken };
    };
    return .{ .model = model };
}

/// The import settings beside the model at `absolute`; the defaults for a file
/// that is not there or broken, as every loader has it.
fn settingsOf(files: Files, allocator: Allocator, absolute: []const u8) error{OutOfMemory}!import_settings.Settings {
    const bytes = (try readBeside(files, allocator, absolute, import_settings.suffix, import_settings.max_bytes)) orelse return import_settings.default;
    defer allocator.free(bytes);
    var diag = import_settings.Diag{};
    return import_settings.parse(allocator, bytes, &diag) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else import_settings.default;
}

fn readBeside(files: Files, allocator: Allocator, absolute: []const u8, suffix: []const u8, limit: usize) error{OutOfMemory}!?[]u8 {
    const path = try std.mem.concat(allocator, u8, &.{ absolute, suffix });
    defer allocator.free(path);
    return files.read(allocator, path, limit + 1);
}

/// The files a `.gltf` names, through the same reader. It is handed paths
/// `gltf.externalPath` has decoded and accepted.
const Beside = struct {
    files: Files,
    folder: []const u8,

    fn resolver(self: *Beside) gltf.Resolver {
        return .{ .ctx = self, .loadFn = load };
    }

    fn load(ctx: *anyopaque, allocator: Allocator, relative: []const u8) anyerror![]u8 {
        const self: *Beside = @ptrCast(@alignCast(ctx));
        const path = try std.fs.path.join(allocator, &.{ self.folder, relative });
        defer allocator.free(path);
        return self.files.read(allocator, path, gltf.max_file_bytes) orelse error.FileNotFound;
    }
};

test {
    _ = @import("kept_clips_tests.zig");
    _ = @import("kept_files_memory_tests.zig");
}
