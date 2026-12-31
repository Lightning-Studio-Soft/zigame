//! **`make_body` and `get_body`** (docs/PHYSICS.md → "A body from a
//! skeleton"): the capsules, boxes and joints that make a skinned character
//! fall. `make_body` fits them to the model's own bones and flesh
//! (`physics/body_fit.zig`), saves them beside the model as
//! `<model>.body.json` and makes ONE `edit:` checkpoint; `get_body` reads the
//! file back as the simulation reads it. Both answer the same report: each part
//! with its size, its weight and how far its joint bends, and what is wrong
//! with the file, line by line.
//!
//! A file that is there already may have been corrected by hand, so it is
//! written over only when asked (`replace`). A refusal is an answer
//! (`refused`), never an error.
const std = @import("std");
const api = @import("api.zig");
const Session = @import("ops.zig").Session;
const asset_path = @import("../assets/asset_path.zig");
const gltf = @import("../assets/gltf.zig");
const import_settings = @import("../assets/import_settings.zig");
const math = @import("../math/vec.zig");
const rig_mod = @import("../animation/rig.zig");
const skeleton_body = @import("../physics/skeleton_body.zig");
const body_fit = @import("../physics/body_fit.zig");
const body_plan = @import("../physics/body_plan.zig");
const body_words = @import("../physics/body_words.zig");
const log = @import("../util/log.zig").scoped(.physics);

const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;
const Report = api.BodyReport;

/// `make_body`, the vtable entry.
pub fn opMakeBody(ctx: *anyopaque, allocator: Allocator, request: api.MakeBodyRequest) api.Error!Report {
    const session: *Session = @ptrCast(@alignCast(ctx));
    var report = Report{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(report.arena);
    const arena = report.arena.allocator();
    var open = (try openModel(session, arena, &report, request.model)) orelse return report;
    if (!std.math.isFinite(request.mass) or request.mass < 0 or request.mass > skeleton_body.max_mass)
        return refuse(&report, "mass is the whole body's in kilograms, or 0 to weigh it by its size, not {d}", .{request.mass});
    if (session.project.exists(report.file) and !request.replace)
        return refuse(&report, "{s} is there already, and may have been corrected by hand: replace fits it again", .{report.file});

    const body = try arena.create(skeleton_body.Body);
    const fitted = body_fit.fitRig(arena, &open.model, open.import_root, &open.rig, .{ .mass = request.mass }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoSkeleton => return refuse(&report, "{s} {s}", .{ report.model, rig_mod.whyNone(&open.model) }),
    };
    body.* = fitted.body;
    const text = try skeleton_body.encode(arena, body);
    session.project.writeFile(report.file, text) catch |err| return switch (err) {
        error.ReadOnlyProject => refuse(&report, "this project is open read-only", .{}),
        else => refuse(&report, "{s} could not be written ({s})", .{ report.file, @errorName(err) }),
    };
    report.written = true;
    try describe(arena, &report, &open, body, text);
    log.info("make_body: {s} ({d} parts, {d:.1} kg)", .{ report.file, report.parts.len, report.mass });

    if (request.checkpoint) {
        const caption = try std.fmt.allocPrint(arena, "Fitted a body to {s}", .{report.model});
        const done = session.ops().checkpoint(session.allocator, .{ .summary = caption, .kind = .direct_edit }) catch |err| {
            log.warn("make_body: no checkpoint ({s}); the file is still there", .{@errorName(err)});
            return report;
        };
        Session.freeCheckpointResult(session.allocator, done);
    }
    return report;
}

/// `get_body`, the vtable entry.
pub fn opGetBody(ctx: *anyopaque, allocator: Allocator, request: api.GetBodyRequest) api.Error!Report {
    const session: *Session = @ptrCast(@alignCast(ctx));
    var report = Report{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(report.arena);
    const arena = report.arena.allocator();
    const model = skeleton_body.modelOf(request.model) orelse request.model;
    var open = (try openModel(session, arena, &report, model)) orelse return report;
    if (!session.project.exists(report.file)) return refuse(&report, "{s} has no body yet: make_body fits one to it", .{report.model});
    const text = session.project.readFile(arena, report.file, skeleton_body.max_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(&report, "{s} cannot be read ({s})", .{ report.file, @errorName(err) }),
    };
    const body = try arena.create(skeleton_body.Body);
    var diag: skeleton_body.Diag = .{};
    skeleton_body.parse(arena, text, body, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(&report, "{s}: {s}", .{ report.file, diag.message() }),
    };
    try describe(arena, &report, &open, body, text);
    return report;
}

/// A model with its skeleton read, all in the report's arena.
const Open = struct {
    model: gltf.Model,
    import_root: math.Mat,
    rig: rig_mod.Rig,
};

/// Read the model a request names, and fill the report's first lines; null
/// with the reason in `report.refused` when it can't have a body.
fn openModel(session: *Session, arena: Allocator, report: *Report, asked: []const u8) api.Error!?Open {
    var buffer: [asset_path.max_path_len]u8 = undefined;
    const path = asset_path.normalize(&buffer, asked) orelse {
        report.refused = try std.fmt.allocPrint(arena, "\"{s}\" is not the path of a model", .{asked});
        return null;
    };
    report.model = try arena.dupe(u8, path);
    report.file = try std.mem.concat(arena, u8, &.{ path, skeleton_body.suffix });
    if (asset_path.escapesProject(path) or asset_path.kindOf(path) != .gltf) {
        report.refused = try std.fmt.allocPrint(arena, "{s} is not a model under assets/ (a .glb or .gltf)", .{asked});
        return null;
    }
    if (!session.project.exists(path)) {
        report.refused = try std.fmt.allocPrint(arena, "there is no {s}", .{path});
        return null;
    }
    const absolute = session.project.resolve(arena, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            report.refused = try std.fmt.allocPrint(arena, "{s} is not inside the project", .{path});
            return null;
        },
    };
    var diag = gltf.Diag{};
    const model = gltf.loadFile(arena, absolute, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            report.refused = try std.fmt.allocPrint(arena, "{s} is not a model this engine reads ({s}{s}{s})", .{ path, @errorName(err), if (diag.length > 0) ": " else "", diag.message() });
            return null;
        },
    };
    const import_root = import_settings.read(arena, &session.project, path).modelImport().rootMatrix();
    const rig = rig_mod.of(arena, &model, import_root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoSkeleton => {
            report.refused = if (model.skins.len == 0)
                try std.fmt.allocPrint(arena, "{s} has no skeleton: a body's parts follow a skinned model's bones, and a model without any falls as one RigidBody", .{path})
            else
                try std.fmt.allocPrint(arena, "{s} {s}", .{ path, rig_mod.whyNone(&model) });
            return null;
        },
    };
    return .{ .model = model, .import_root = import_root, .rig = rig };
}

fn refuse(report: *Report, comptime format: []const u8, args: anytype) error{OutOfMemory}!Report {
    report.refused = try std.fmt.allocPrint(report.arena.allocator(), format, args);
    return report.*;
}

/// Fill the report from the body as it stands on its model.
fn describe(arena: Allocator, report: *Report, open: *const Open, body: *const skeleton_body.Body, text: []const u8) error{OutOfMemory}!void {
    const rest = try body_plan.restOf(arena, &open.model, open.import_root);
    var problems: std.ArrayList(body_plan.Problem) = .empty;
    const plan = try body_plan.put(arena, &open.model, rest, body, &problems);

    var skeleton: std.Io.Writer.Allocating = .init(arena);
    open.rig.write(&skeleton.writer) catch return error.OutOfMemory;
    report.skeleton = skeleton.written();
    report.height = open.rig.height();
    report.ignored = @intCast(body.ignored().len);
    report.stiff_limbs = try body_fit.stiffLimbs(arena, &open.model, &open.rig, body);

    const parts = try arena.alloc(api.BodyPart, plan.count);
    for (parts, plan.list(), 0..) |*out, *part, index| {
        const row = &body.list()[part.row];
        const wide = 2 * (part.half[0] + part.radius);
        const long = 2 * (part.half[1] + part.radius);
        const deep = 2 * (part.half[2] + part.radius);
        report.mass += part.mass;
        var bones: u32 = 0;
        for (plan.part_of) |owner| bones += @intFromBool(owner == index);
        out.* = .{
            .bone = try arena.dupe(u8, row.getBone()),
            .above = if (part.above == body_plan.no_part) "" else try arena.dupe(u8, body.list()[plan.parts[part.above].row].getBone()),
            .shape = @tagName(part.shape),
            .size = .{ wide, long, deep },
            .mass = part.mass,
            .bones = bones,
            .bend = degrees(part.joint.bend),
            .side = degrees(part.joint.side),
            .twist = degrees(part.joint.twist),
        };
    }
    report.parts = parts;

    const told = try arena.alloc(api.BodyProblem, problems.items.len);
    for (told, problems.items) |*out, problem| {
        var buffer: [body_words.capacity]u8 = undefined;
        out.* = .{
            .line = skeleton_body.lineOf(text, body_words.tableOf(problem.kind), problem.row),
            .is_error = body_words.isError(problem.kind),
            .text = try arena.dupe(u8, body_words.write(&buffer, &open.model, body, problem)),
        };
    }
    report.problems = told;
    report.ok = true;
}

fn degrees(range: [2]f32) [2]f32 {
    return .{ math.toDegrees(range[0]), math.toDegrees(range[1]) };
}

// ─── The answer, for every door ─────────────────────────────────────────────

/// The report as lines a person and an agent both read. Every line of a body
/// with the most parts it may have still fits an answer's budget.
pub fn writeText(writer: *std.Io.Writer, report: *const Report) std.Io.Writer.Error!void {
    try writer.print("{s}: {d} part{s}, {d:.1} kg, {d:.2} m tall; the skeleton has {s}\n", .{
        report.file, report.parts.len, if (report.parts.len == 1) "" else "s", report.mass, report.height, report.skeleton,
    });
    for (report.parts) |*part| {
        try writer.print("  {s}", .{part.bone});
        if (part.above.len > 0) try writer.print(" on {s}", .{part.above});
        if (std.mem.eql(u8, part.shape, "box")) {
            try writer.print(": box {d:.2} x {d:.2} x {d:.2} m", .{ part.size[0], part.size[1], part.size[2] });
        } else if (std.mem.eql(u8, part.shape, "sphere")) {
            try writer.print(": sphere {d:.2} m", .{part.size[0]});
        } else {
            try writer.print(": capsule {d:.2} long, {d:.2} thick", .{ part.size[1], part.size[0] });
        }
        try writer.print(", {d:.1} kg", .{part.mass});
        if (part.above.len > 0) {
            for ([_][]const u8{ "bend", "side", "twist" }, [_][2]f32{ part.bend, part.side, part.twist }) |name, range| {
                if (range[0] == 0 and range[1] == 0) continue;
                try writer.print(", {s} {d:.0}..{d:.0}", .{ name, range[0], range[1] });
            }
        }
        try writer.writeByte('\n');
    }
    if (report.stiff_limbs > 0) {
        const one = report.stiff_limbs == 1;
        try writer.print("  {d} limb{s} no part and {s} hang{s} from (a body has at most {d})\n", .{ report.stiff_limbs, if (one) " has" else "s have", if (one) "goes stiff with what it" else "go stiff with what they", if (one) "s" else "", skeleton_body.max_parts });
    }
    for (report.problems) |problem| {
        try writer.print("{s}", .{if (problem.is_error) "error" else "warning"});
        if (problem.line) |line| try writer.print(" (line {d})", .{line});
        try writer.print(": {s}\n", .{problem.text});
    }
}

/// The report as JSON (`--json`).
pub fn writeJson(json: *Stringify, report: *const Report) Stringify.Error!void {
    try json.beginObject();
    inline for (.{ "ok", "refused", "model", "file", "written", "skeleton" }) |field| {
        try json.objectField(field);
        try json.write(@field(report, field));
    }
    try json.objectField("mass");
    try json.write(rounded(report.mass));
    try json.objectField("height");
    try json.write(rounded(report.height));
    inline for (.{ "ignored", "stiff_limbs" }) |field| {
        try json.objectField(field);
        try json.write(@field(report, field));
    }
    try json.objectField("parts");
    try json.beginArray();
    for (report.parts) |*part| {
        try json.beginObject();
        inline for (.{ "bone", "above", "shape", "bones" }) |field| {
            try json.objectField(field);
            try json.write(@field(part, field));
        }
        try json.objectField("mass");
        try json.write(rounded(part.mass));
        inline for (.{ "size", "bend", "side", "twist" }) |field| {
            try json.objectField(field);
            try json.beginArray();
            for (@field(part, field)) |value| try json.write(rounded(value));
            try json.endArray();
        }
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("problems");
    try json.beginArray();
    for (report.problems) |problem| {
        try json.beginObject();
        try json.objectField("line");
        try json.write(problem.line);
        try json.objectField("severity");
        try json.write(if (problem.is_error) "error" else "warning");
        try json.objectField("message");
        try json.write(problem.text);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

/// To a thousandth: `0.28`, not `0.2800000011920929`.
fn rounded(value: f32) f64 {
    return @round(@as(f64, value) * 1000.0) / 1000.0;
}

test {
    _ = @import("body_ops_tests.zig");
}
