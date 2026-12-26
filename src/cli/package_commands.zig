//! **`zigame add`, `zigame packages` and `zigame tool`** — the command-line
//! doors of the package and project-tool ops (docs/PROJECT_FORMAT.md →
//! "Packages", "Project tools"). Core tier on purpose: `cli/commands.zig`
//! opens the session and hands its `api.Ops` here, so what a person sees on
//! the terminal is tested in the fast `zig build test`, not only in a binary.
//!
//! The words are the MCP door's (`mcp/tools.describePackageError`), and the
//! JSON is its too (`--json`), so the three doors say one thing.
const std = @import("std");
const api = @import("../ops/api.zig");
const args = @import("args.zig");
const mcp_tools = @import("../mcp/tools.zig");
const shell_word = @import("../util/shell_word.zig");

const Writer = std.Io.Writer;

/// The exit codes `cli/commands.zig` uses: done.
pub const exit_ok: u8 = 0;
/// The op refused or failed (the reason is printed).
pub const exit_failure: u8 = 1;
/// The command line was wrong (a tool's arguments that do not fit its schema too).
pub const exit_usage: u8 = 2;

/// What a package command was asked, from the parsed command line.
pub const PackagesCommand = struct {
    action: args.PackagesAction,
    /// The URL (`add`) or the package name (`update`, `rm`); unused for `ls`.
    target: []const u8 = "",
    rev: ?[]const u8 = null,
    force: bool = false,
    json: bool = false,
};

/// `zigame packages [dir] ls|add|update|rm` (and `zigame add`): the op, then
/// what it did in one or two lines. Refusals print the op's own words.
pub fn packages(arena: std.mem.Allocator, ops: api.Ops, command: PackagesCommand, out: *Writer) !u8 {
    if (command.action == .ls) return listPackages(arena, ops, command.json, out);
    var failure: api.PackageFailure = .{};
    const change = switch (command.action) {
        .ls => unreachable,
        .add => ops.addPackage(arena, .{ .url = command.target, .rev = command.rev, .failure = &failure }),
        .update => ops.updatePackage(arena, .{ .name = command.target, .rev = command.rev, .failure = &failure }),
        .rm => ops.removePackage(arena, .{ .name = command.target, .force = command.force, .failure = &failure }),
    } catch |err| {
        try out.print("zigame: {s}", .{mcp_tools.describePackageError(err)});
        if (failure.message().len > 0) try out.print(". {s}", .{failure.message()});
        try out.writeByte('\n');
        return exit_failure;
    };
    if (command.json) {
        try out.print("{{\"name\":{f},\"version\":{f},\"url\":{f},\"rev\":{f},\"hash\":{f},\"previous_rev\":{f},\"was_modified\":{},\"aside\":{f},\"files\":{d},\"commit\":{f}}}\n", .{
            std.json.fmt(change.name, .{}),
            std.json.fmt(change.version, .{}),
            std.json.fmt(change.url, .{}),
            std.json.fmt(change.rev, .{}),
            std.json.fmt(change.hash, .{}),
            std.json.fmt(change.previous_rev, .{}),
            change.was_modified,
            std.json.fmt(change.aside, .{}),
            change.files,
            std.json.fmt(change.commit, .{}),
        });
        return exit_ok;
    }
    switch (command.action) {
        .rm => try out.print("removed {s}: packages/{s}/ and its project.json entry\n", .{ change.name, change.name }),
        else => {
            try out.print("{s} {s} {s} at {s} ({d} files, {s})\n", .{
                if (command.action == .add) "added" else "updated",
                change.name,
                change.version,
                change.rev[0..@min(change.rev.len, 12)],
                change.files,
                change.hash,
            });
            for (change.scripts) |script| try out.print("  behaviour {s}\n", .{script});
        },
    }
    const edits = try change.editsText(arena);
    if (edits.len > 0) try out.print("  note: its files had been edited by hand; {s}\n", .{edits});
    if (change.aside.len > 0) try out.print("  `zigame aside restore {f}`, in the project's folder, puts them back\n", .{shell_word.of(change.aside)});
    for (change.used_by) |path| try out.print("  note: {s} still names it\n", .{path});
    if (change.commit.len > 0) {
        try out.print("  checkpoint {s}\n", .{change.commit[0..@min(change.commit.len, 7)]});
    } else if (change.checkpoint_error) |err| {
        try out.print("  not checkpointed ({s})\n", .{@errorName(err)});
    }
    return exit_ok;
}

/// `zigame packages [dir] ls`: every package with its state; exit 1 when one
/// is modified, missing or invalid (the same packages `check` refuses).
pub fn listPackages(arena: std.mem.Allocator, ops: api.Ops, json_output: bool, out: *Writer) !u8 {
    const listed = ops.listPackages(arena) catch |err| {
        try out.print("zigame: {s}\n", .{mcp_tools.describeOpsError(err)});
        return exit_failure;
    };
    if (json_output) {
        var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
        try mcp_tools.writePackageListJson(&json, listed);
        try out.writeByte('\n');
        return exit_ok;
    }
    if (listed.packages.len == 0) try out.writeAll("no packages (`zigame add <git-url>` adds one)\n");
    var broken = false;
    for (listed.packages) |package_info| {
        try out.print("  {s:<10} {s} {s}", .{ @tagName(package_info.state), package_info.name, package_info.version });
        if (package_info.url.len > 0) try out.print("  ({s} @ {s})", .{ package_info.url, package_info.rev[0..@min(package_info.rev.len, 12)] });
        try out.writeByte('\n');
        for (package_info.scripts) |script| try out.print("      behaviour {s}\n", .{script});
        for (package_info.prefabs) |prefab_path| try out.print("      prefab    {s}\n", .{prefab_path});
        if (package_info.problem.len > 0) try out.print("      {s}\n", .{package_info.problem});
        if (package_info.state != .ok and package_info.state != .unrecorded) broken = true;
    }
    for (listed.skipped) |line| try out.print("  skipped: {s}\n", .{line});
    return if (broken) exit_failure else exit_ok;
}

/// What a tool command was asked.
pub const ToolCommand = struct {
    /// The project folder as typed, for the hint lines.
    dir: []const u8,
    /// `ls`, or a tool's name.
    name: []const u8,
    /// The arguments as JSON; null is `{}`.
    arguments: ?[]const u8 = null,
    json: bool = false,
    /// The scene a change is saved into when there is no git to checkpoint it.
    scene_path: []const u8,
};

/// `zigame tool <dir> ls` lists the project's tools; `zigame tool <dir> <name>
/// [json]` runs one AS THE PERSON — no approval, they typed it — and, when it
/// changed the scene, makes one `edit:` checkpoint (which saves the scene; with
/// no git the scene is still saved, as every CLI edit is).
pub fn tool(arena: std.mem.Allocator, ops: api.Ops, command: ToolCommand, out: *Writer) !u8 {
    if (std.mem.eql(u8, command.name, "ls")) {
        if (command.arguments != null) {
            try out.writeAll("zigame: `zigame tool <dir> ls` takes nothing more\n");
            return exit_usage;
        }
        const listed = ops.listProjectTools(arena) catch |err| {
            try out.print("zigame: {s}\n", .{mcp_tools.describeOpsError(err)});
            return exit_failure;
        };
        if (command.json) {
            var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
            try mcp_tools.writeProjectToolsJson(&json, listed);
            try out.writeByte('\n');
            return exit_ok;
        }
        if (listed.tools.len == 0 and listed.problems.len == 0) try out.writeAll("no project tools (tools/*.lua registers them: docs/PROJECT_FORMAT.md -> \"Project tools\")\n");
        for (listed.tools) |registered| try out.print("  {s:<24} {s}  ({s})\n", .{ registered.name, registered.description, registered.file });
        for (listed.problems) |problem| try out.print("{s}: error: {s}\n", .{ problem.file, problem.message });
        return if (listed.problems.len > 0) exit_failure else exit_ok;
    }
    const result = ops.callProjectTool(arena, .{ .name = command.name, .arguments_json = command.arguments orelse "{}", .checkpoint = .direct_edit }) catch |err| switch (err) {
        error.NotFound => {
            try out.print("zigame: no project tool called \"{s}\" (`zigame tool {f} ls` lists them and what failed to register)\n", .{ command.name, shell_word.of(command.dir) });
            return exit_failure;
        },
        else => {
            try out.print("zigame: {s}\n", .{mcp_tools.describeOpsError(err)});
            return exit_failure;
        },
    };
    if (result.err.len > 0) {
        try out.print("zigame: {s}{s}\n", .{ if (result.invalid_arguments) "bad arguments: " else "", result.err });
        return if (result.invalid_arguments) exit_usage else exit_failure;
    }
    try out.print("{s}\n", .{result.value_json});
    if (result.changed and !command.json) {
        if (result.commit.len > 0) {
            try out.print("  changed the scene: checkpoint {s}\n", .{result.commit[0..@min(result.commit.len, 7)]});
        } else if (result.checkpoint_error != null) {
            ops.saveScene(command.scene_path) catch |err| {
                try out.print("zigame: {s}\n", .{mcp_tools.describeOpsError(err)});
                return exit_failure;
            };
            try out.print("  changed the scene: saved {s} (not checkpointed: no git)\n", .{command.scene_path});
        }
    }
    return exit_ok;
}

test {
    _ = @import("package_commands_tests.zig");
}
