//! `zigame check` for borrowed clips (docs/RENDERING.md → "Clips from another
//! model"): every `assets/**/<model>.clips.json` reads, its model and the ones
//! it borrows from are there and have skeletons that are alike, and each clip
//! and bone it names is one of theirs. A clip that isn't borrowed is played as
//! nothing at all, and nothing on the screen says why.
//!
//! An **error** is a row or a file that does nothing as written; a **warning**
//! is one that does something else than it says.
const std = @import("std");
const project_mod = @import("project.zig");
const asset_path = @import("../assets/asset_path.zig");
const asset_usage = @import("../assets/usage.zig");
const gltf = @import("../assets/gltf.zig");
const clip_file = @import("../animation/clip_file.zig");
const kept_clips = @import("../animation/kept_clips.zig");
const layer_names = @import("../animation/layer_names.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const retarget = @import("../animation/retarget.zig");
const layer_check = @import("layer_check.zig");

const Allocator = std.mem.Allocator;
const Project = project_mod.Project;
const Hint = layer_check.Hint;

/// Check every file of borrowed clips in the project. `collector` has
/// `add(severity, path, line, comptime fmt, args)`.
pub fn checkProject(allocator: Allocator, project: *const Project, collector: anytype) error{OutOfMemory}!void {
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    try asset_usage.listFiles(allocator, project, asset_path.assets_dir, clip_file.suffix, &names);
    for (names.items) |path| try checkFile(allocator, project, collector, path);
}

fn checkFile(allocator: Allocator, project: *const Project, collector: anytype, path: []const u8) error{OutOfMemory}!void {
    const text = project.readFile(allocator, path, clip_file.max_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return collector.add(.err, path, null, "cannot read ({s})", .{@errorName(err)}),
    };
    defer allocator.free(text);
    var problem: clip_file.Problem = .{};
    var file = clip_file.parse(allocator, text, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return collector.add(.err, path, problem.line, "{s}{s}{s}", .{ problem.where(), if (problem.where().len > 0) ": " else "", problem.what }),
    };
    defer file.deinit();
    if (file.unknown) |unknown| try collector.add(.warn, path, unknown.line, "{s} is no key this zigame knows: it is left out (clips, bones, turns, stride, feet and hands are)", .{unknown.where});

    const model_path = clip_file.modelOf(path) orelse return;
    if (asset_path.kindOf(model_path) != .gltf) {
        return collector.add(.warn, path, null, "borrowed clips go beside the model that plays them and are called after it, like assets/hero.glb" ++ clip_file.suffix, .{});
    }
    var model = switch (try kept_clips.lent(.disk, allocator, project.root, model_path)) {
        .model => |found| found,
        .refused => |refused| return switch (refused) {
            .missing => collector.add(.warn, path, null, "there is no {s} to play these", .{model_path}),
            else => collector.add(.warn, path, null, "{s} does not read, so what it borrows was not looked at", .{model_path}),
        },
    };
    defer model.deinit();
    if (model.skins.len == 0) return collector.add(.err, path, null, "{s} has no skeleton, so it plays no clip of another's", .{model_path});
    const absolute = project.resolve(allocator, model_path) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory;
    defer allocator.free(absolute);
    try kept_clips.addPoses(.disk, allocator, absolute, model_path, &model);
    var room = clip_file.Room{};
    for (file.lenders, 0..) |*lender, index| {
        const of = Lending{ .path = path, .text = text, .model_path = model_path, .model = &model, .lender = lender, .before = file.lenders[0..index], .room = &room };
        try of.check(allocator, project, collector);
    }
}

/// What one model lends another, looked at.
const Lending = struct {
    path: []const u8,
    text: []const u8,
    model_path: []const u8,
    model: *const gltf.Model,
    lender: *const clip_file.Lender,
    /// Those listed above it: a name of theirs is taken.
    before: []const clip_file.Lender,
    /// What they left of what one model can borrow.
    room: *clip_file.Room,

    fn line(self: *const Lending, name: []const u8) ?u32 {
        return clip_file.lineOf(self.text, self.lender.file, name);
    }

    fn check(self: *const Lending, allocator: Allocator, project: *const Project, collector: anytype) error{OutOfMemory}!void {
        const file = self.lender.file;
        if (std.mem.eql(u8, file, self.model_path)) return collector.add(.err, self.path, self.line(""), "{s} has its own clips already: it borrows them of another model", .{file});
        var other = switch (try kept_clips.lent(.disk, allocator, project.root, file)) {
            .model => |found| found,
            .refused => |refused| return collector.add(.err, self.path, self.line(""), "\"{s}\": {s}", .{ file, refused.words() }),
        };
        defer other.deinit();
        try self.checkClips(collector, &other);
        try self.checkBones(collector, &other);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const way = retarget.Retarget.init(arena.allocator(), self.model, &other, self.lender.options) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoSkeleton => return collector.add(.err, self.path, self.line(""), "\"{s}\": {s}", .{ file, kept_clips.Refused.no_skeleton.words() }),
            error.NothingAlike => return collector.add(.err, self.path, self.line(""), "\"{s}\": {s}: say which bone follows which in \"bones\"", .{ file, kept_clips.Refused.nothing_alike.words() }),
        };
        for (try way.idleLimbs(arena.allocator())) |bone| {
            try collector.add(.warn, self.path, self.line(""), "\"{s}\" has nothing \"{s}\" and the bones after it could follow, so they stay as they are at rest: say what they follow in \"bones\", or \"\" when that is right", .{ file, self.model.nodes[bone].name });
        }
    }

    fn checkClips(self: *const Lending, collector: anytype, other: *const gltf.Model) error{OutOfMemory}!void {
        const file = self.lender.file;
        if (other.animations.len == 0) return collector.add(.err, self.path, self.line(""), "\"{s}\" has no clips to lend", .{file});
        const clips = self.lender.clips orelse {
            if (other.animations.len > clip_file.max_clips) try collector.add(.warn, self.path, self.line(""), "\"{s}\" has {d} clips and 256 are borrowed: name the ones to have in \"clips\"", .{ file, other.animations.len });
            for (other.animations[0..@min(other.animations.len, clip_file.max_clips)]) |*clip| {
                if (self.model.findAnimation(clip.name) == null and !self.room.take(self.model, other, clip)) return self.full(collector, other, clip.name, self.line(""));
            }
            return;
        };
        for (clips) |*clip| {
            const at = self.line(clip.name);
            const source = other.findAnimation(clip.from) orelse {
                var hint = Hint.of(layer_names.nearestClip(other, clip.from));
                try collector.add(.err, self.path, at, "\"{s}\" is to be the clip \"{s}\", which {s} does not have{s}", .{ clip.name, clip.from, file, hint.text() });
                continue;
            };
            if (self.model.findAnimation(clip.name)) |own| {
                try collector.add(.warn, self.path, at, "\"{s}\" is a {s} of {s} too, and that is what plays: give the borrowed one another name", .{ clip.name, if (own.source == .pose) "pose" else "clip", self.model_path });
            } else if (self.lentBefore(clip.name)) |earlier| {
                try collector.add(.warn, self.path, at, "\"{s}\" is borrowed from {s} already, and that is what plays: give this one another name", .{ clip.name, earlier });
            } else if (!self.room.take(self.model, other, source)) return self.full(collector, other, clip.name, at);
        }
    }

    fn full(self: *const Lending, collector: anytype, other: *const gltf.Model, name: []const u8, at: ?u32) error{OutOfMemory}!void {
        return collector.add(.err, self.path, at, "\"{s}\" and what comes after it is left out: with skeletons of this size {s} has room for {d:.0} minutes of borrowed clips: borrow only what it plays", .{ name, self.model_path, @floor(clip_file.Room.whole(self.model, other) / 60) });
    }

    /// Who lends a clip by this name before this one does.
    fn lentBefore(self: *const Lending, name: []const u8) ?[]const u8 {
        for (self.before) |*lender| for (lender.clips orelse continue) |*clip| if (std.mem.eql(u8, clip.name, name)) return lender.file;
        return null;
    }

    fn checkBones(self: *const Lending, collector: anytype, other: *const gltf.Model) error{OutOfMemory}!void {
        for (self.lender.options.bones) |*pair| {
            if (limb_ik.nodeNamed(self.model, pair.bone) == null) {
                try self.noBone(collector, pair.bone, self.model, self.model_path, pair.bone);
            } else if (pair.from.len > 0 and limb_ik.nodeNamed(other, pair.from) == null) {
                try self.noBone(collector, pair.bone, other, self.lender.file, pair.from);
            }
        }
        for (self.lender.options.turns) |*turned| {
            if (limb_ik.nodeNamed(self.model, turned.bone) == null) try self.noBone(collector, turned.bone, self.model, self.model_path, turned.bone);
        }
    }

    fn noBone(self: *const Lending, collector: anytype, row: []const u8, model: *const gltf.Model, whose: []const u8, bone: []const u8) error{OutOfMemory}!void {
        var hint = Hint.of(layer_names.nearestBone(model, bone));
        try collector.add(.err, self.path, self.line(row), "{s} has no bone \"{s}\"{s}", .{ whose, bone, hint.text() });
    }
};

test {
    _ = @import("clip_check_tests.zig");
}
