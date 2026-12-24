//! **Clips borrowed from another model, as a file** (docs/RENDERING.md →
//! "Clips from another model"): which clips of which model this one plays too,
//! and what to correct about how their bones were matched, in a plain file
//! beside it, `assets/hero.glb.clips.json`:
//!
//! ```json
//! {
//!   "assets/models/fighter.glb": {
//!     "clips": { "Walk": "walk_forward", "Idle": "idle" },
//!     "bones": { "Spine2": "chest", "LeftHand": "hand.L", "Cape1": "" },
//!     "turns": { "LeftArm": [0, 0, 6] },
//!     "stride": 0.9,
//!     "feet": true,
//!     "hands": true
//!   }
//! }
//! ```
//!
//! `clips` names each clip as this model is to call it, then as the other does;
//! left out, it borrows all of them by their own names. `bones` says for a bone
//! of this model which of the other's it follows, "" for none. `turns` are
//! degrees about the model's axes, for a bone that comes out turned. `stride` is
//! how long its steps are beside the other's, when not as its legs are.
//! `feet` and `hands` false leaves them where the turns put them.
//!
//! Only the clips in the other's own file are borrowed, never what it borrows
//! itself.
const std = @import("std");
const asset_path = @import("../assets/asset_path.zig");
const gltf = @import("../assets/gltf.zig");
const bone_pairs = @import("bone_pairs.zig");
const pose_file = @import("pose_file.zig");
const retarget = @import("retarget.zig");

const Allocator = std.mem.Allocator;

/// What the file's name ends in, after the model's.
pub const suffix = ".clips.json";
/// Most models one borrows from, clips from one of them, and bones corrected.
pub const max_lenders: usize = 16;
pub const max_clips: usize = 256;
pub const max_corrections: usize = 256;
/// Bytes of a clip's name here, as many as an `Animator` holds, of what the
/// other model calls a clip or a bone, and of a path.
pub const max_name: usize = 63;
pub const max_theirs: usize = 256;
pub const max_path: usize = 255;
/// Largest file read.
pub const max_bytes: usize = 256 * 1024;
/// Most bone poses one model keeps of borrowed clips: the bones of both
/// skeletons times the pictures (`Room`). Two people of sixty bones have room
/// for 38 minutes; a small file could ask for days.
pub const max_bone_poses: usize = 8 << 20;

/// The file of `model` (`assets/hero.glb`), in `buffer`; null when the name
/// does not fit.
pub fn pathFor(buffer: []u8, model: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buffer, "{s}{s}", .{ model, suffix }) catch null;
}

/// The model a file is beside, or null when `path` is no such file.
pub fn modelOf(path: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, path, suffix) or path.len == suffix.len) return null;
    return path[0 .. path.len - suffix.len];
}

/// One clip: what this model calls it, and what the other does.
pub const Clip = struct { name: []const u8, from: []const u8 };

/// What is borrowed from one model.
pub const Lender = struct {
    /// The other model, from the project's root.
    file: []const u8,
    /// Null: every clip it has.
    clips: ?[]const Clip = null,
    options: retarget.Options = .{},
};

/// What was read of a file. `deinit` frees it.
pub const File = struct {
    arena: std.heap.ArenaAllocator,
    lenders: []const Lender = &.{},
    /// The first of the keys this zigame doesn't know, which it makes nothing
    /// of. Writing the file again would lose them.
    unknown: ?pose_file.Unknown = null,

    pub fn deinit(self: *File) void {
        self.arena.deinit();
    }

    /// What is borrowed from `file`, or null.
    pub fn find(self: *const File, file: []const u8) ?*const Lender {
        for (self.lenders) |*lender| if (std.mem.eql(u8, lender.file, file)) return lender;
        return null;
    }
};

/// What is wrong with a file, and where in it.
pub const Problem = struct {
    where_buffer: [max_path + max_name + 32]u8 = @splat(0),
    where_len: u16 = 0,
    what: []const u8 = "",
    /// The line, from 1, or null.
    line: ?u32 = null,

    pub fn where(self: *const Problem) []const u8 {
        return self.where_buffer[0..self.where_len];
    }

    fn set(self: *Problem, what: []const u8, comptime format: []const u8, args: anytype) error{Invalid} {
        const text = std.fmt.bufPrint(&self.where_buffer, format, args) catch "";
        self.where_len = @intCast(text.len);
        self.what = what;
        return error.Invalid;
    }
};

pub const ParseError = error{ Invalid, OutOfMemory };

/// Read the bytes of a file. On `error.Invalid`, `problem` says what is wrong.
pub fn parse(allocator: Allocator, bytes: []const u8, problem: *Problem) ParseError!File {
    if (bytes.len > max_bytes) return problem.set("the file is too big", "", .{});
    var file = File{ .arena = .init(allocator) };
    errdefer file.deinit();
    const scratch = file.arena.allocator();
    var scanner = std.json.Scanner.initCompleteInput(scratch, bytes);
    var diagnostics: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&diagnostics);
    const root = std.json.parseFromTokenSourceLeaky(std.json.Value, scratch, &scanner, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        problem.line = @intCast(@min(diagnostics.getLine(), std.math.maxInt(u32)));
        return problem.set(if (err == error.DuplicateField) "a name is there twice" else "not JSON", "", .{});
    };
    if (root != .object) return problem.set("a file of borrowed clips is an object: {\"assets/models/other.glb\": {\"clips\": {\"Walk\": \"walk\"}}}", "", .{});
    if (root.object.count() > max_lenders) return problem.set("more than 16 models to borrow from", "", .{});
    const lenders = try scratch.alloc(Lender, root.object.count());
    var entries = root.object.iterator();
    var count: usize = 0;
    while (entries.next()) |entry| : (count += 1) {
        const reading = Reading{ .bytes = bytes, .file = entry.key_ptr.*, .problem = problem, .unknown = &file.unknown };
        lenders[count] = try reading.lender(scratch, entry.value_ptr.*);
    }
    file.lenders = lenders;
    return file;
}

/// One lender of a file, being read.
const Reading = struct {
    bytes: []const u8,
    file: []const u8,
    problem: *Problem,
    unknown: *?pose_file.Unknown,

    fn lender(self: *const Reading, scratch: Allocator, value: std.json.Value) ParseError!Lender {
        if (self.file.len == 0 or self.file.len > max_path) return self.refuse("", "the model's path has 1 to 255 letters");
        if (asset_path.escapesProject(self.file)) return self.refuse("", "a model in this project, from its root");
        if (asset_path.kindOf(self.file) != .gltf) return self.refuse("", "a .glb or .gltf is what has clips to lend");
        if (value != .object) return self.refuse("", "what is borrowed: {\"clips\": {\"Walk\": \"walk\"}}, or {} for every clip");
        var out = Lender{ .file = self.file };
        var fields = value.object.iterator();
        while (fields.next()) |field| {
            const key = field.key_ptr.*;
            const said = field.value_ptr.*;
            if (std.mem.eql(u8, key, "clips")) {
                out.clips = try self.clips(scratch, said);
            } else if (std.mem.eql(u8, key, "bones")) {
                out.options.bones = try self.bones(scratch, said);
            } else if (std.mem.eql(u8, key, "turns")) {
                out.options.turns = try self.turns(scratch, said);
            } else if (std.mem.eql(u8, key, "stride")) {
                const stride = number(said) orelse return self.refuse(key, "a number over 0: how long its steps are beside the other's");
                if (!(stride >= 0.001 and stride <= 1000)) return self.refuse(key, "0.001 to 1000");
                out.options.stride = stride;
            } else if (std.mem.eql(u8, key, "feet") or std.mem.eql(u8, key, "hands")) {
                if (said != .bool) return self.refuse(key, "true or false");
                if (key[0] == 'f') out.options.feet = said.bool else out.options.hands = said.bool;
            } else if (self.unknown.* == null) {
                self.unknown.* = .{ .where = try std.fmt.allocPrint(scratch, "\"{s}\" \"{s}\"", .{ self.file, short(key, max_name) }), .line = lineOf(self.bytes, self.file, key) };
            }
        }
        return out;
    }

    fn clips(self: *const Reading, scratch: Allocator, value: std.json.Value) ParseError![]const Clip {
        const listed = try self.table("clips", value, max_clips, "the clips by the name they get here: {\"Walk\": \"walk_forward\"}");
        const out = try scratch.alloc(Clip, listed.count());
        var entries = listed.iterator();
        var count: usize = 0;
        while (entries.next()) |entry| : (count += 1) {
            const name = entry.key_ptr.*;
            if (name.len == 0 or name.len > max_name) return self.refuse(name, std.fmt.comptimePrint("a clip's name has 1 to {d} letters", .{max_name}));
            const from = entry.value_ptr.*;
            if (from != .string or from.string.len == 0 or from.string.len > max_theirs) return self.refuse(name, "what the other model calls the clip");
            out[count] = .{ .name = name, .from = from.string };
        }
        return out;
    }

    fn bones(self: *const Reading, scratch: Allocator, value: std.json.Value) ParseError![]const bone_pairs.Named {
        const listed = try self.table("bones", value, max_corrections, "this model's bones and the other's: {\"Spine2\": \"chest\"}");
        const out = try scratch.alloc(bone_pairs.Named, listed.count());
        var entries = listed.iterator();
        var count: usize = 0;
        while (entries.next()) |entry| : (count += 1) {
            const from = entry.value_ptr.*;
            if (from != .string or from.string.len > max_theirs) return self.refuse(entry.key_ptr.*, "the bone of the other model it follows, or \"\" for none");
            out[count] = .{ .bone = entry.key_ptr.*, .from = from.string };
        }
        return out;
    }

    fn turns(self: *const Reading, scratch: Allocator, value: std.json.Value) ParseError![]const retarget.Turned {
        const listed = try self.table("turns", value, max_corrections, "degrees by bone: {\"LeftArm\": [0, 0, 6]}");
        const out = try scratch.alloc(retarget.Turned, listed.count());
        var entries = listed.iterator();
        var count: usize = 0;
        while (entries.next()) |entry| : (count += 1) {
            out[count] = .{ .bone = entry.key_ptr.*, .turn = lanes(entry.value_ptr.*) orelse return self.refuse(entry.key_ptr.*, "three numbers, degrees") };
        }
        return out;
    }

    fn table(self: *const Reading, key: []const u8, value: std.json.Value, most: usize, what: []const u8) error{Invalid}!std.json.ObjectMap {
        if (value != .object) return self.refuse(key, what);
        if (value.object.count() > most) return self.refuse(key, "more than 256 of them");
        return value.object;
    }

    /// Say `what` is wrong with `name` of this lender, or with the lender
    /// itself (no name), and on which line.
    fn refuse(self: *const Reading, name: []const u8, what: []const u8) error{Invalid} {
        self.problem.line = lineOf(self.bytes, self.file, name);
        if (name.len == 0) return self.problem.set(what, "\"{s}\"", .{short(self.file, max_path)});
        return self.problem.set(what, "\"{s}\" \"{s}\"", .{ short(self.file, max_path), short(name, max_name) });
    }
};

/// The line, from 1, on which the lender `file` starts in a file's text, or
/// `name` in it (a key of it, a clip, a bone; empty: the lender itself); null
/// when it isn't there as it is spelled here.
pub fn lineOf(text: []const u8, file: []const u8, name: []const u8) ?u32 {
    var line: u32 = 1;
    var depth: usize = 0;
    var inside = false;
    var at: usize = 0;
    while (at < text.len) : (at += 1) switch (text[at]) {
        '\n' => line += 1,
        '"' => {
            const start = at + 1;
            at = start;
            while (at < text.len and text[at] != '"') at += if (text[at] == '\\') 2 else 1;
            const key = text[start..@min(at, text.len)];
            if (depth == 1) inside = std.mem.eql(u8, key, file);
            if (depth == 1 and inside and name.len == 0) return line;
            if (depth >= 2 and inside and std.mem.eql(u8, key, name)) return line;
        },
        '[', '{' => depth += 1,
        ']', '}' => depth -|= 1,
        else => {},
    };
    return null;
}

/// No name is longer in a message than it may be in a file.
fn short(name: []const u8, most: usize) []const u8 {
    return name[0..@min(name.len, most)];
}

fn number(value: std.json.Value) ?f32 {
    const out: f32 = switch (value) {
        .integer => |whole| @floatFromInt(whole),
        .float => |part| @floatCast(part),
        else => return null,
    };
    return if (std.math.isFinite(out)) out else null;
}

/// Three finite numbers, or null.
pub fn lanes(value: std.json.Value) ?[3]f32 {
    if (value != .array or value.array.items.len != 3) return null;
    var out: [3]f32 = undefined;
    for (value.array.items, &out) |item, *lane| {
        lane.* = number(item) orelse return null;
        if (@abs(lane.*) > 1e6) return null;
    }
    return out;
}

/// The file's text for `lenders`. Caller frees.
pub fn encode(allocator: Allocator, lenders: []const Lender) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    write(&out.writer, lenders) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn write(writer: *std.Io.Writer, lenders: []const Lender) std.Io.Writer.Error!void {
    try writer.writeAll("{");
    for (lenders, 0..) |*lender, index| {
        try writer.writeAll(if (index == 0) "\n  " else ",\n  ");
        try std.json.Stringify.encodeJsonString(lender.file, .{}, writer);
        try writer.writeAll(": {");
        var keys: usize = 0;
        if (lender.clips) |clips| {
            try openTable(writer, &keys, "clips");
            for (clips, 0..) |*clip, row| try writePair(writer, row, clip.name, clip.from);
            try writer.writeAll(if (clips.len == 0) "}" else "\n    }");
        }
        const options = &lender.options;
        if (options.bones.len > 0) {
            try openTable(writer, &keys, "bones");
            for (options.bones, 0..) |*bone, row| try writePair(writer, row, bone.bone, bone.from);
            try writer.writeAll("\n    }");
        }
        if (options.turns.len > 0) {
            try openTable(writer, &keys, "turns");
            for (options.turns, 0..) |*turned, row| {
                try writer.writeAll(if (row == 0) "\n      " else ",\n      ");
                try std.json.Stringify.encodeJsonString(turned.bone, .{}, writer);
                try writer.print(": [{d}, {d}, {d}]", .{ readable(turned.turn[0]), readable(turned.turn[1]), readable(turned.turn[2]) });
            }
            try writer.writeAll("\n    }");
        }
        if (options.stride) |stride| {
            try openKey(writer, &keys, "stride");
            try writer.print("{d}", .{readable(stride)});
        }
        if (!options.feet) {
            try openKey(writer, &keys, "feet");
            try writer.writeAll("false");
        }
        if (!options.hands) {
            try openKey(writer, &keys, "hands");
            try writer.writeAll("false");
        }
        try writer.writeAll(if (keys == 0) "}" else "\n  }");
    }
    try writer.writeAll(if (lenders.len == 0) "}\n" else "\n}\n");
}

fn openKey(writer: *std.Io.Writer, keys: *usize, name: []const u8) std.Io.Writer.Error!void {
    try writer.writeAll(if (keys.* == 0) "\n    " else ",\n    ");
    keys.* += 1;
    try writer.print("\"{s}\": ", .{name});
}

fn openTable(writer: *std.Io.Writer, keys: *usize, name: []const u8) std.Io.Writer.Error!void {
    try openKey(writer, keys, name);
    try writer.writeAll("{");
}

fn writePair(writer: *std.Io.Writer, row: usize, name: []const u8, value: []const u8) std.Io.Writer.Error!void {
    try writer.writeAll(if (row == 0) "\n      " else ",\n      ");
    try std.json.Stringify.encodeJsonString(name, .{}, writer);
    try writer.writeAll(": ");
    try std.json.Stringify.encodeJsonString(value, .{}, writer);
}

/// To a thousandth; no negative zero. In 64 bits, so a number read back is
/// written the same again.
fn readable(value: f32) f32 {
    const rounded: f32 = @floatCast(@round(@as(f64, value) * 1000) / 1000);
    return if (rounded == 0) 0 else rounded;
}

/// How much of `max_bone_poses` a model has used.
pub const Room = struct {
    /// Seconds of borrowed clips it has.
    taken: f32 = 0,

    pub fn of(model: *const gltf.Model) Room {
        var self = Room{};
        for (model.animations) |*clip| if (clip.source == .borrowed) {
            self.taken += lengthOf(clip);
        };
        return self;
    }

    /// Seconds it can have in all, beside a model like `other`.
    pub fn whole(model: *const gltf.Model, other: *const gltf.Model) f32 {
        const pictures = max_bone_poses / @max(model.nodes.len + other.nodes.len, 1);
        return @as(f32, @floatFromInt(pictures)) / retarget.rate;
    }

    /// Whether `clip` of `other` still has a place; it is taken when it has.
    pub fn take(self: *Room, model: *const gltf.Model, other: *const gltf.Model, clip: *const gltf.Animation) bool {
        const after = self.taken + lengthOf(clip);
        if (!(after <= whole(model, other))) return false;
        self.taken = after;
        return true;
    }

    /// A clip that stands still is one picture all the same.
    fn lengthOf(clip: *const gltf.Animation) f32 {
        return std.math.clamp(clip.duration, 0, retarget.max_seconds) + 1 / retarget.rate;
    }
};

/// What came of borrowing from one model, by clip.
pub const Lent = struct { name: []const u8, from: []const u8, seconds: f32, fit: retarget.Fit };

pub const BorrowError = retarget.Error;

/// Give `model` the clips `lender` says of `other` (its import settings
/// applied), made over for its skeleton. A clip the other doesn't have, a name
/// the model has already, and what there is no `Room` for is left out: the
/// check says so. `told`, when given, gets a line on each clip (its memory).
pub fn borrow(allocator: Allocator, model: *gltf.Model, other: *const gltf.Model, lender: *const Lender, told: ?*std.ArrayList(Lent)) BorrowError!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const way = try retarget.Retarget.init(arena.allocator(), model, other, lender.options);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const keep = model.arena.allocator();
    var added: std.ArrayList(gltf.Animation) = .empty;
    var room = Room.of(model);
    const count = if (lender.clips) |clips| clips.len else @min(other.animations.len, max_clips);
    for (0..count) |index| {
        const clip: Clip = if (lender.clips) |clips| clips[index] else .{ .name = other.animations[index].name, .from = other.animations[index].name };
        const source = other.findAnimation(clip.from) orelse continue;
        if (clip.name.len == 0 or model.findAnimation(clip.name) != null) continue;
        if (!room.take(model, other, source)) break;
        _ = scratch.reset(.retain_capacity);
        var fit: retarget.Fit = .{};
        try added.append(arena.allocator(), try way.clip(keep, scratch.allocator(), source, try keep.dupe(u8, clip.name), &fit));
        if (told) |list| try list.append(allocator, .{ .name = added.items[added.items.len - 1].name, .from = source.name, .seconds = source.duration, .fit = fit });
    }
    if (added.items.len == 0) return;
    model.animations = try std.mem.concat(keep, gltf.Animation, &.{ model.animations, added.items });
}

test {
    _ = @import("clip_file_tests.zig");
}
