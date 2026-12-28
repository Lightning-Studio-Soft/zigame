//! `zigame check` for the bodies beside skinned models (docs/PHYSICS.md → "A
//! body from a skeleton"): every `assets/**/<model>.body.json` reads, its model
//! is there and has a skeleton, and each row is asked of that skeleton. A part
//! whose bone isn't there is simply missing when the character falls, and
//! nothing on the screen says why.
//!
//! An **error** is a row that does nothing as written; a **warning** is one
//! that does something else than it says (`physics/body_words.zig`). Each comes
//! with the row's line.
const std = @import("std");
const project_mod = @import("project.zig");
const asset_path = @import("../assets/asset_path.zig");
const asset_usage = @import("../assets/usage.zig");
const import_settings = @import("../assets/import_settings.zig");
const layer_check = @import("layer_check.zig");
const body_plan = @import("../physics/body_plan.zig");
const body_words = @import("../physics/body_words.zig");
const skeleton_body = @import("../physics/skeleton_body.zig");
const shell_word = @import("../util/shell_word.zig");

const Allocator = std.mem.Allocator;
const Project = project_mod.Project;

/// Check every body file of the project. `collector` has
/// `add(severity, path, line, comptime fmt, args)`.
pub fn checkProject(allocator: Allocator, project: *const Project, collector: anytype) error{OutOfMemory}!void {
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    try asset_usage.listFiles(allocator, project, asset_path.assets_dir, skeleton_body.suffix, &names);
    for (names.items) |path| try checkFile(allocator, project, collector, path);
}

fn checkFile(allocator: Allocator, project: *const Project, collector: anytype, path: []const u8) error{OutOfMemory}!void {
    const text = project.readFile(allocator, path, skeleton_body.max_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return collector.add(.err, path, null, "cannot read ({s})", .{@errorName(err)}),
    };
    defer allocator.free(text);
    const body = try allocator.create(skeleton_body.Body);
    defer allocator.destroy(body);
    var diag: skeleton_body.Diag = .{};
    skeleton_body.parse(allocator, text, body, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return collector.add(.err, path, null, "{s}", .{diag.message()}),
    };

    const model_path = skeleton_body.modelOf(path) orelse return;
    if (asset_path.kindOf(model_path) != .gltf) {
        return collector.add(.warn, path, null, "a body goes beside its model and is called after it, like assets/hero.glb" ++ skeleton_body.suffix, .{});
    }
    if (!project.exists(model_path)) return collector.add(.warn, path, null, "there is no {s} for this to be the body of", .{model_path});
    var loaded: layer_check.Loaded = .{};
    defer loaded.deinit();
    const model = (try loaded.get(allocator, project, model_path)) orelse
        return collector.add(.warn, path, null, "{s} does not read, so its body was not looked at", .{model_path});
    if (model.skins.len == 0) return collector.add(.err, path, null, "{s} has no skeleton, so there are no bones for these parts to move", .{model_path});
    if (body.list().len == 0) return collector.add(.err, path, null, "the body has no parts: write it again with zigame body <dir> make {f}", .{shell_word.ofProject(model_path, "<model>")});

    const settings = import_settings.read(allocator, project, model_path).modelImport();
    const rest = try body_plan.restOf(allocator, model, settings.rootMatrix());
    defer allocator.free(rest);
    var problems: std.ArrayList(body_plan.Problem) = .empty;
    defer problems.deinit(allocator);
    var plan = try body_plan.put(allocator, model, rest, body, &problems);
    defer plan.deinit(allocator);
    for (problems.items) |problem| {
        var buffer: [body_words.capacity]u8 = undefined;
        const line = skeleton_body.lineOf(text, body_words.tableOf(problem.kind), problem.row);
        try collector.add(if (body_words.isError(problem.kind)) .err else .warn, path, line, "{s}", .{body_words.write(&buffer, model, body, problem)});
    }
}

test {
    _ = @import("body_check_tests.zig");
}
