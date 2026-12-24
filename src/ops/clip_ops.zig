//! **`borrow_clips`** (docs/RENDERING.md → "Clips from another model"): have
//! one character play the clips of another. It writes `<model>.clips.json`
//! (`animation/clip_file.zig`) in ONE `edit:` checkpoint, and answers what came
//! of it: each clip and how well its feet and hands get where they belong,
//! which bone follows which, and the limbs that follow nothing. What it answers
//! is worked out as the loaders do it (`animation/kept_clips.zig`), not read
//! back from the file.
//!
//! What a request says joins what the file says already, so a correction made
//! by hand stays. A refusal is an answer (`refused`), never an error, and
//! changes nothing.
const std = @import("std");
const api = @import("api.zig");
const Session = @import("ops.zig").Session;
const asset_path = @import("../assets/asset_path.zig");
const gltf = @import("../assets/gltf.zig");
const bone_pairs = @import("../animation/bone_pairs.zig");
const clip_file = @import("../animation/clip_file.zig");
const kept_clips = @import("../animation/kept_clips.zig");
const layer_names = @import("../animation/layer_names.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const retarget = @import("../animation/retarget.zig");
const log = @import("../util/log.zig").scoped(.animation);

const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;
const Report = api.BorrowClipsReport;
const Request = api.BorrowClipsRequest;
const Clip = clip_file.Clip;
const Lender = clip_file.Lender;

/// `borrow_clips`, the vtable entry.
pub fn opBorrowClips(ctx: *anyopaque, allocator: Allocator, request: Request) api.Error!Report {
    const session: *Session = @ptrCast(@alignCast(ctx));
    var report = Report{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(report.arena);
    borrow(session, report.arena.allocator(), &report, &request) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Refused => {},
    };
    return report;
}

const Refusal = error{ Refused, OutOfMemory };

/// Say why not. What it returns is the error to return.
fn refuse(report: *Report, comptime format: []const u8, args: anytype) Refusal {
    report.refused = std.fmt.allocPrint(report.arena.allocator(), format, args) catch return error.OutOfMemory;
    return error.Refused;
}

fn borrow(session: *Session, arena: Allocator, report: *Report, request: *const Request) Refusal!void {
    report.model = try modelPath(arena, report, request.model);
    report.file = try std.mem.concat(arena, u8, &.{ report.model, clip_file.suffix });
    var model = try open(session, report, report.model);
    defer model.deinit();
    if (model.skins.len == 0) return refuse(report, "{s} has no skeleton, so it plays no clip of another's", .{report.model});
    const absolute = session.project.resolve(arena, report.model) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else refuse(report, "{s} is not inside the project", .{report.model});
    try kept_clips.addPoses(.disk, session.allocator, absolute, report.model, &model);

    const now = try fileNow(session, arena, report);
    const kept = now.lenders;
    var lenders = kept;
    if (request.from.len > 0) {
        const from = try modelPath(arena, report, request.from);
        if (std.mem.eql(u8, from, report.model)) return refuse(report, "{s} has its own clips already: from names another model", .{from});
        lenders = if (request.remove) try without(arena, report, kept, from, request) else try with(session, arena, report, kept, from, request, &model);
    } else if (request.remove or request.clips_json.len > 0 or request.bones_json.len > 0 or request.turns_json.len > 0 or request.stride != null or request.feet != null or request.hands != null) {
        return refuse(report, "from names the model whose clips they are", .{});
    }
    const text = try clip_file.encode(arena, lenders);
    // What the file would be refused for is refused here.
    var problem: clip_file.Problem = .{};
    if (clip_file.parse(session.allocator, text, &problem)) |parsed| {
        var fine = parsed;
        fine.deinit();
    } else |err| return if (err == error.OutOfMemory) error.OutOfMemory else refuse(report, "{s}{s}{s}", .{ problem.where(), if (problem.where().len > 0) ": " else "", problem.what });

    report.lenders = try describe(session, arena, report, lenders, &model, request.detail);
    if (request.from.len > 0 and !request.remove) for (report.lenders) |*lender| {
        // Nothing to write that borrows nothing.
        if (lender.refused.len > 0 and std.mem.eql(u8, lender.file, lenders[lenders.len - 1].file) and lenders.len > kept.len) return refuse(report, "{s}: {s}", .{ lender.file, lender.refused });
    };
    if (request.from.len > 0 and !std.mem.eql(u8, text, try clip_file.encode(arena, kept))) {
        if (now.unknown) |unknown| return refuse(report, "{s} has {s}, which this zigame doesn't know and writing the file would lose: correct it, or use the zigame that wrote it", .{ report.file, unknown.where });
        try save(session, arena, report, lenders, text, request);
    }
    report.ok = true;
}

/// `asked` as the path of a model in the project.
fn modelPath(arena: Allocator, report: *Report, asked: []const u8) Refusal![]const u8 {
    var buffer: [asset_path.max_path_len]u8 = undefined;
    const path = asset_path.normalize(&buffer, asked) orelse return refuse(report, "\"{s}\" is not the path of a model", .{asked});
    if (asset_path.escapesProject(path) or asset_path.kindOf(path) != .gltf) return refuse(report, "{s} is not a model under assets/ (a .glb or .gltf)", .{asked});
    return arena.dupe(u8, path);
}

fn open(session: *Session, report: *Report, path: []const u8) Refusal!gltf.Model {
    return switch (try kept_clips.lent(.disk, session.allocator, session.project.root, path)) {
        .model => |model| model,
        .refused => |refused| refuse(report, "{s}: {s}", .{ path, refused.words() }),
    };
}

/// What the file says now; nothing when there is none. Its memory is the
/// arena's, and goes with it.
fn fileNow(session: *Session, arena: Allocator, report: *Report) Refusal!clip_file.File {
    if (!session.project.exists(report.file)) return .{ .arena = .init(arena) };
    const text = session.project.readFile(arena, report.file, clip_file.max_bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => refuse(report, "{s} cannot be read ({s})", .{ report.file, @errorName(err) }),
    };
    var problem: clip_file.Problem = .{};
    return clip_file.parse(arena, text, &problem) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Invalid => refuse(report, "{s}, line {d}: {s}{s}{s}", .{ report.file, problem.line orelse 1, problem.where(), if (problem.where().len > 0) ": " else "", problem.what }),
    };
}

fn indexOf(lenders: []const Lender, file: []const u8) ?usize {
    for (lenders, 0..) |*lender, index| if (std.mem.eql(u8, lender.file, file)) return index;
    return null;
}

/// `kept` with what `request` says of `from`.
fn with(session: *Session, arena: Allocator, report: *Report, kept: []const Lender, from: []const u8, request: *const Request, model: *const gltf.Model) Refusal![]const Lender {
    var other = try open(session, report, from);
    defer other.deinit();
    if (other.animations.len == 0) return refuse(report, "{s} has no clips to lend", .{from});
    const at = indexOf(kept, from);
    var lender = if (at) |index| kept[index] else Lender{ .file = from };
    if (request.clips_json.len > 0) {
        var clips: std.ArrayList(Clip) = .empty;
        if (at != null) try clips.appendSlice(arena, lender.clips orelse try everyClip(arena, model, &other));
        const asked = try clipsIn(arena, report, request.clips_json);
        for (asked) |clip| {
            if (other.findAnimation(clip.from) == null) return refuse(report, "{s} has no clip \"{s}\"{s}", .{ from, clip.from, try meant(arena, layer_names.nearestClip(&other, clip.from)) });
            if (model.findAnimation(clip.name)) |own| return refuse(report, "{s} has a {s} \"{s}\" of its own, and that is what would play: give the borrowed one another name, like {{\"{s} 2\": \"{s}\"}}", .{ report.model, if (own.source == .pose) "pose" else "clip", clip.name, clip.name, clip.from });
            for (kept, 0..) |*earlier, index| if (at == null or index != at.?) for (earlier.clips orelse continue) |*taken| if (std.mem.eql(u8, taken.name, clip.name)) {
                return refuse(report, "\"{s}\" is borrowed from {s} already: give this one another name", .{ clip.name, earlier.file });
            };
            for (clips.items) |*there| {
                if (!std.mem.eql(u8, there.name, clip.name)) continue;
                there.* = clip;
                break;
            } else try clips.append(arena, clip);
        }
        lender.clips = clips.items;
    }
    lender.options.bones = try bonesWith(arena, report, lender.options.bones, request.bones_json, model, &other, from);
    lender.options.turns = try turnsWith(arena, report, lender.options.turns, request.turns_json, model);
    if (request.stride) |stride| lender.options.stride = if (stride == 0) null else stride;
    if (request.feet) |feet| lender.options.feet = feet;
    if (request.hands) |hands| lender.options.hands = hands;
    var out: std.ArrayList(Lender) = .empty;
    try out.appendSlice(arena, kept);
    if (at) |index| out.items[index] = lender else try out.append(arena, lender);
    return out.items;
}

/// `kept` without the clips `request` names of `from`, or without `from`.
fn without(arena: Allocator, report: *Report, kept: []const Lender, from: []const u8, request: *const Request) Refusal![]const Lender {
    const at = indexOf(kept, from) orelse return refuse(report, "{s} borrows nothing of {s}", .{ report.model, from });
    var out: std.ArrayList(Lender) = .empty;
    try out.appendSlice(arena, kept);
    if (request.clips_json.len > 0) {
        const clips = kept[at].clips orelse return refuse(report, "{s} borrows every clip of {s}: name the ones to have instead, with clips and without remove", .{ report.model, from });
        const asked = try clipsIn(arena, report, request.clips_json);
        var left: std.ArrayList(Clip) = .empty;
        for (clips) |clip| {
            const goes = for (asked) |*gone| {
                if (std.mem.eql(u8, gone.name, clip.name)) break true;
            } else false;
            if (!goes) try left.append(arena, clip);
        }
        if (left.items.len + asked.len != clips.len) return refuse(report, "not every one of those is borrowed from {s}", .{from});
        out.items[at].clips = left.items;
        if (left.items.len > 0) return out.items;
    }
    _ = out.orderedRemove(at);
    return out.items;
}

/// Every clip of `other` by its own name, those that would play here.
fn everyClip(arena: Allocator, model: *const gltf.Model, other: *const gltf.Model) error{OutOfMemory}![]const Clip {
    var clips: std.ArrayList(Clip) = .empty;
    for (other.animations) |*clip| if (model.findAnimation(clip.name) == null) try clips.append(arena, .{ .name = try arena.dupe(u8, clip.name), .from = try arena.dupe(u8, clip.name) });
    return clips.items;
}

fn valueIn(arena: Allocator, report: *Report, text: []const u8, what: []const u8) Refusal!std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else refuse(report, "{s}", .{what});
}

/// `{"Here": "there"}`, or `["Both"]`.
fn clipsIn(arena: Allocator, report: *Report, text: []const u8) Refusal![]const Clip {
    const what = "clips is {\"Walk\": \"walk_forward\"}, each clip by its name here and there, or a list of names";
    var clips: std.ArrayList(Clip) = .empty;
    switch (try valueIn(arena, report, text, what)) {
        .array => |list| for (list.items) |item| {
            if (item != .string) return refuse(report, "{s}", .{what});
            try clips.append(arena, .{ .name = item.string, .from = item.string });
        },
        .object => |named| {
            var each = named.iterator();
            while (each.next()) |entry| {
                if (entry.value_ptr.* != .string) return refuse(report, "{s}", .{what});
                try clips.append(arena, .{ .name = entry.key_ptr.*, .from = entry.value_ptr.string });
            }
        },
        else => return refuse(report, "{s}", .{what}),
    }
    if (clips.items.len == 0) return refuse(report, "clips names none", .{});
    return clips.items;
}

fn bonesWith(arena: Allocator, report: *Report, kept: []const bone_pairs.Named, text: []const u8, model: *const gltf.Model, other: *const gltf.Model, from: []const u8) Refusal![]const bone_pairs.Named {
    if (text.len == 0) return kept;
    const what = "bones is {\"Spine2\": \"chest\"}, a bone of this model and the one it follows, \"\" for none, null to have it found again";
    const asked = try valueIn(arena, report, text, what);
    if (asked != .object) return refuse(report, "{s}", .{what});
    var bones: std.ArrayList(bone_pairs.Named) = .empty;
    try bones.appendSlice(arena, kept);
    var each = asked.object.iterator();
    while (each.next()) |entry| {
        const bone = entry.key_ptr.*;
        if (limb_ik.nodeNamed(model, bone) == null) return refuse(report, "{s} has no bone \"{s}\"{s}", .{ report.model, bone, try meant(arena, layer_names.nearestBone(model, bone)) });
        for (bones.items, 0..) |*there, index| if (std.mem.eql(u8, there.bone, bone)) {
            _ = bones.orderedRemove(index);
            break;
        };
        switch (entry.value_ptr.*) {
            .null => {},
            .string => |name| {
                if (name.len > 0 and limb_ik.nodeNamed(other, name) == null) return refuse(report, "{s} has no bone \"{s}\"{s}", .{ from, name, try meant(arena, layer_names.nearestBone(other, name)) });
                try bones.append(arena, .{ .bone = bone, .from = name });
            },
            else => return refuse(report, "{s}", .{what}),
        }
    }
    return bones.items;
}

fn turnsWith(arena: Allocator, report: *Report, kept: []const retarget.Turned, text: []const u8, model: *const gltf.Model) Refusal![]const retarget.Turned {
    if (text.len == 0) return kept;
    const what = "turns is {\"LeftArm\": [0, 0, 6]}, degrees about the model's axes a bone is turned by on top, or null for none";
    const asked = try valueIn(arena, report, text, what);
    if (asked != .object) return refuse(report, "{s}", .{what});
    var turns: std.ArrayList(retarget.Turned) = .empty;
    try turns.appendSlice(arena, kept);
    var each = asked.object.iterator();
    while (each.next()) |entry| {
        const bone = entry.key_ptr.*;
        if (limb_ik.nodeNamed(model, bone) == null) return refuse(report, "{s} has no bone \"{s}\"{s}", .{ report.model, bone, try meant(arena, layer_names.nearestBone(model, bone)) });
        for (turns.items, 0..) |*there, index| if (std.mem.eql(u8, there.bone, bone)) {
            _ = turns.orderedRemove(index);
            break;
        };
        if (entry.value_ptr.* == .null) continue;
        try turns.append(arena, .{ .bone = bone, .turn = clip_file.lanes(entry.value_ptr.*) orelse return refuse(report, "{s}", .{what}) });
    }
    return turns.items;
}

/// `; did you mean "Walk"?`, or nothing.
fn meant(arena: Allocator, nearest: ?[]const u8) error{OutOfMemory}![]const u8 {
    return if (nearest) |name| std.fmt.allocPrint(arena, "; did you mean \"{s}\"?", .{name}) else "";
}

/// What comes of `lenders`: every clip made over, as a loader does it. `model`
/// gets them.
fn describe(session: *Session, arena: Allocator, report: *Report, lenders: []const Lender, model: *gltf.Model, detail: bool) error{OutOfMemory}![]const api.ClipLender {
    const out = try arena.alloc(api.ClipLender, lenders.len);
    for (lenders, out) |*lender, *row| {
        const options = &lender.options;
        row.* = .{ .file = lender.file, .all = lender.clips == null, .stride_said = options.stride != null, .feet = options.feet, .hands = options.hands };
        var other = switch (try kept_clips.lent(.disk, session.allocator, session.project.root, lender.file)) {
            .model => |found| found,
            .refused => |refused| {
                row.refused = refused.words();
                continue;
            },
        };
        defer other.deinit();
        row.left_out = try leftOut(arena, report.model, model, &other, lender);
        var scratch = std.heap.ArenaAllocator.init(session.allocator);
        defer scratch.deinit();
        const way = retarget.Retarget.init(scratch.allocator(), model, &other, options.*) catch |err| {
            row.refused = switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NoSkeleton => kept_clips.Refused.no_skeleton.words(),
                error.NothingAlike => kept_clips.Refused.nothing_alike.words(),
            };
            continue;
        };
        report.leg = way.legLength();
        row.stride = way.size;
        row.bone_count = @intCast(way.pairs.list.len);
        if (detail) row.bones = try followed(arena, model, &other, way.pairs.list);
        const idle = try way.idleLimbs(scratch.allocator());
        const names = try arena.alloc([]const u8, idle.len);
        for (names, idle) |*name, bone| name.* = try arena.dupe(u8, model.nodes[bone].name);
        row.idle = names;
        var told: std.ArrayList(clip_file.Lent) = .empty;
        defer told.deinit(session.allocator);
        clip_file.borrow(session.allocator, model, &other, lender, &told) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // `Retarget.init` has just said yes to both.
            error.NoSkeleton, error.NothingAlike => unreachable,
        };
        const clips = try arena.alloc(api.BorrowedClip, told.items.len);
        for (clips, told.items) |*clip, *lent| clip.* = .{
            .name = try arena.dupe(u8, lent.name),
            .from = try arena.dupe(u8, lent.from),
            .seconds = lent.seconds,
            .feet_off = lent.fit.feet_off,
            .hands_off = lent.fit.hands_off,
            .grounded = lent.fit.grounded,
            .together = lent.fit.together,
        };
        row.clips = clips;
    }
    return out;
}

/// The clips `lender` is to give `model` and doesn't, with the reasons.
fn leftOut(arena: Allocator, path: []const u8, model: *const gltf.Model, other: *const gltf.Model, lender: *const Lender) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (lender.clips) |clips| {
        for (clips) |*clip| if (other.findAnimation(clip.from) == null) {
            try out.append(arena, try std.fmt.allocPrint(arena, "\"{s}\": {s} has no clip \"{s}\"", .{ clip.name, lender.file, clip.from }));
        } else if (model.findAnimation(clip.name) != null) {
            try out.append(arena, try std.fmt.allocPrint(arena, "\"{s}\": {s} has one by that name already", .{ clip.name, path }));
        };
    } else for (other.animations) |*clip| if (model.findAnimation(clip.name) != null) {
        try out.append(arena, try std.fmt.allocPrint(arena, "\"{s}\": {s} has one by that name already", .{ clip.name, path }));
    };
    return out.items;
}

fn followed(arena: Allocator, model: *const gltf.Model, other: *const gltf.Model, pairs: []const bone_pairs.Pair) error{OutOfMemory}![]const api.FollowedBone {
    const bones = try arena.alloc(api.FollowedBone, pairs.len);
    for (bones, pairs) |*bone, *pair| bone.* = .{
        .bone = try arena.dupe(u8, model.nodes[pair.bone].name),
        .follows = try arena.dupe(u8, other.nodes[pair.from].name),
        .next = if (pair.from == pair.to) "" else try arena.dupe(u8, other.nodes[pair.to].name),
        .share = if (pair.from == pair.to) 1 else pair.share,
        .why = switch (pair.why) {
            .file => .file,
            .name => .name,
            .place => .place,
        },
    };
    return bones;
}

/// Write the file (no file when nothing is borrowed any more), have it play
/// from the next frame on, and make the checkpoint.
fn save(session: *Session, arena: Allocator, report: *Report, lenders: []const Lender, text: []const u8, request: *const Request) Refusal!void {
    if (lenders.len > 0) {
        session.project.writeFile(report.file, text) catch |err| return switch (err) {
            error.ReadOnlyProject => refuse(report, "this project is open read-only", .{}),
            error.OutOfMemory => error.OutOfMemory,
            else => refuse(report, "{s} could not be written ({s})", .{ report.file, @errorName(err) }),
        };
    } else {
        const absolute = session.project.resolve(arena, report.file) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else refuse(report, "{s} is not inside the project", .{report.file});
        std.Io.Dir.cwd().deleteFile(session.io, absolute) catch |err| return refuse(report, "{s} could not be deleted ({s})", .{ report.file, @errorName(err) });
    }
    report.written = true;
    session.onAssetChanged(report.file, if (lenders.len > 0) .modified else .deleted);
    log.info("borrow_clips: {s} borrows from {d} models", .{ report.model, lenders.len });
    if (!request.checkpoint) return;
    const caption = try std.fmt.allocPrint(arena, "{s} {s} clips of {s}", .{ report.model, if (request.remove) "gave back" else "borrows", request.from });
    const done = session.ops().checkpoint(session.allocator, .{ .summary = caption, .kind = .direct_edit }) catch |err| {
        log.warn("borrow_clips: no checkpoint ({s}); the file is there", .{@errorName(err)});
        return;
    };
    Session.freeCheckpointResult(session.allocator, done);
}

/// How many characters of clips an answer has without `detail` (a tool's answer
/// stays under `mcp/answer_budget.zig`'s ceiling), and of the rest of each
/// kind.
const clips_chars = 2_000;
const names_chars = 500;

/// The lines `zigame asset <dir> borrow` prints and the tool answers.
pub fn writeText(writer: *std.Io.Writer, report: *const Report, detail: bool) std.Io.Writer.Error!void {
    if (report.lenders.len == 0) {
        try writer.print("{s} borrows no clips{s}\n", .{ report.model, if (report.written) " any more" else "" });
        return;
    }
    var room: usize = if (detail) std.math.maxInt(usize) else clips_chars;
    for (report.lenders) |*lender| {
        if (lender.refused.len > 0) {
            try writer.print("{s} is to lend {s} clips: {s}\n", .{ lender.file, report.model, lender.refused });
            continue;
        }
        try writer.print("{s} plays {d} clip{s} of {s}\n", .{ report.model, lender.clips.len, if (lender.clips.len == 1) "" else "s", lender.file });
        var buffer: [768]u8 = undefined;
        // The ones with something to say come first.
        var shown: usize = 0;
        for ([_]bool{ true, false }) |troubled| for (lender.clips) |*clip| {
            if (isShort(clip, report.leg) != troubled) continue;
            const line = clipLine(&buffer, clip, report.leg);
            if (line.len > room) continue;
            room -= line.len;
            shown += 1;
            try writer.writeAll(line);
        };
        if (shown < lender.clips.len) try writer.print("  and {d} more (detail lists them)\n", .{lender.clips.len - shown});
        try writer.print("  its steps are {d} times as long, {s}\n", .{ rounded(lender.stride), if (lender.stride_said) "as the file says" else "as its legs are long" });
        if (!lender.feet or !lender.hands) try writer.print("  {s} are left where the bones above put them\n", .{if (lender.feet) "hands" else if (lender.hands) "feet" else "feet and hands"});
        try writer.print("  {d} of its bones follow one of the other's{s}\n", .{ lender.bone_count, if (detail) ":" else " (detail lists them)" });
        for (lender.bones) |*bone| {
            try writer.print("    {s} follows {s}", .{ bone.bone, bone.follows });
            if (bone.next.len > 0) try writer.print(" and {s}, {d:.0} % of the way", .{ bone.next, bone.share * 100 });
            try writer.print(" (by {s})\n", .{@tagName(bone.why)});
        }
        try writeList(writer, "  nothing there is like these limbs, which stay as they are at rest: ", lender.idle, detail);
        try writeList(writer, "  not borrowed: ", lender.left_out, detail);
    }
    if (report.written) try writer.print("written to {s}\n", .{report.file});
}

/// A foot or a hand that misses by more than a fiftieth of the leg.
fn isShort(clip: *const api.BorrowedClip, leg: f32) bool {
    return @max(clip.feet_off, clip.hands_off) > 0.02 * leg;
}

fn clipLine(buffer: []u8, clip: *const api.BorrowedClip, leg: f32) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    writeClip(&writer, clip, leg) catch {};
    return writer.buffered();
}

fn writeClip(writer: *std.Io.Writer, clip: *const api.BorrowedClip, leg: f32) std.Io.Writer.Error!void {
    try writer.print("  \"{s}\"", .{clip.name});
    if (!std.mem.eql(u8, clip.name, clip.from)) try writer.print(" (their \"{s}\")", .{clip.from});
    try writer.print(" {d:.2} s", .{clip.seconds});
    if (clip.grounded > 0.01) try writer.print(", hands held to the ground for {d:.0} % of it", .{clip.grounded * 100});
    if (clip.together > 0.01) try writer.print(", hands brought together for {d:.0} %", .{clip.together * 100});
    if (clip.feet_off > 0.02 * leg) try writer.print(", a foot up to {d:.3} m short of where it belongs", .{clip.feet_off});
    if (clip.hands_off > 0.02 * leg) try writer.print(", a hand up to {d:.3} m short", .{clip.hands_off});
    try writer.writeByte('\n');
}

fn writeList(writer: *std.Io.Writer, what: []const u8, names: []const []const u8, detail: bool) std.Io.Writer.Error!void {
    if (names.len == 0) return;
    try writer.writeAll(what);
    var written: usize = 0;
    for (names, 0..) |name, index| {
        if (!detail and written > names_chars) {
            try writer.print(" and {d} more (detail names them)", .{names.len - index});
            break;
        }
        try writer.print("{s}{s}", .{ if (index > 0) "; " else "", name });
        written += name.len + 2;
    }
    try writer.writeByte('\n');
}

/// The report as JSON (`--json`).
pub fn writeJson(json: *Stringify, report: *const Report) Stringify.Error!void {
    try json.beginObject();
    inline for (.{ "ok", "refused", "model", "file", "written" }) |field| {
        try json.objectField(field);
        try json.write(@field(report, field));
    }
    try json.objectField("lenders");
    try json.beginArray();
    for (report.lenders) |*lender| {
        try json.beginObject();
        inline for (.{ "file", "refused", "all", "feet", "hands", "bone_count", "idle", "left_out" }) |field| {
            try json.objectField(field);
            try json.write(@field(lender, field));
        }
        try json.objectField("stride");
        try json.write(rounded(lender.stride));
        try json.objectField("clips");
        try json.beginArray();
        for (lender.clips) |*clip| {
            try json.beginObject();
            inline for (.{ "name", "from" }) |field| {
                try json.objectField(field);
                try json.write(@field(clip, field));
            }
            inline for (.{ "seconds", "feet_off", "hands_off", "grounded", "together" }) |field| {
                try json.objectField(field);
                try json.write(rounded(@field(clip, field)));
            }
            try json.endObject();
        }
        try json.endArray();
        try json.objectField("bones");
        try json.beginArray();
        for (lender.bones) |*bone| {
            try json.beginObject();
            inline for (.{ "bone", "follows", "next" }) |field| {
                try json.objectField(field);
                try json.write(@field(bone, field));
            }
            try json.objectField("share");
            try json.write(rounded(bone.share));
            try json.objectField("why");
            try json.write(@tagName(bone.why));
            try json.endObject();
        }
        try json.endArray();
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

/// To a thousandth; no negative zero.
fn rounded(value: f32) f64 {
    const near = @round(@as(f64, value) * 1000) / 1000;
    return if (near == 0) 0 else near;
}

test {
    _ = @import("clip_ops_tests.zig");
}
