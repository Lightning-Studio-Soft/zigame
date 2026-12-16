//! `write_publish_workflow` through the MCP tool, on a real session: the
//! agent's "set up publishing from GitHub" (docs/PACKAGING.md).
//! The HTTP framing around `tools.call` is `server_tests.zig`'s business; this
//! is the argument mapping and the reply the model reads.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");
const workflow = @import("../package/workflow.zig");
const rt = @import("../package/runtimes_tests.zig");

const allocator = std.testing.allocator;

test "the agent writes the publish workflow for the platforms it names, and is told what was left out" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "My Game", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    const pin = try rt.manifestJson(&.{
        .{ .target = .linux_x86_64, .bytes = rt.linux_runtime },
        .{ .target = .windows_x86_64, .bytes = rt.windows_runtime },
    });
    defer allocator.free(pin);
    const empty_pin = try rt.manifestJson(&.{});
    defer allocator.free(empty_pin);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = session.ops(), .project_dir = root };

    // A pin that names nothing (the engine as it ships): an error to act on.
    session.runtime_manifest_override = empty_pin;
    if ((try reply(ctx, "{}")).isError()) |text| {
        try std.testing.expect(std.mem.indexOf(u8, text, "NotSupported") != null);
    } else return error.TestExpectedError;
    try std.testing.expect(!session.project.exists(workflow.relative_path));

    session.runtime_manifest_override = pin;
    const written = try reply(ctx, "{\"targets\":[\"linux-x86_64\"]}");
    try std.testing.expect(written.isError() == null);
    try std.testing.expect(std.mem.indexOf(u8, written.text, "Wrote .github/workflows/zigame-publish.yml") != null);
    try std.testing.expect(std.mem.indexOf(u8, written.text, "builds linux-x86_64") != null);
    try std.testing.expect(std.mem.indexOf(u8, written.text, "they push the tag") != null);
    try std.testing.expect(session.project.exists(workflow.relative_path));

    // Every pinned platform, and the one without a runtime is named.
    const all = try reply(ctx, "{}");
    try std.testing.expect(std.mem.indexOf(u8, all.text, "Rewrote") != null);
    try std.testing.expect(std.mem.indexOf(u8, all.text, "windows-x86_64, linux-x86_64") != null);
    try std.testing.expect(std.mem.indexOf(u8, all.text, "Not built (no runtime pinned): macos-aarch64") != null);

    // Signed (D27 as a person ruled on 2026-09-27): the jobs sign from
    // repository secrets, which the answer names for the person to set —
    // and the file holds no value, only `secrets.X`.
    const signed = try reply(ctx, "{\"sign\":true}");
    try std.testing.expect(signed.isError() == null);
    try std.testing.expect(std.mem.indexOf(u8, signed.text, "gh secret set <NAME>") != null);
    try std.testing.expect(std.mem.indexOf(u8, signed.text, "ZIGAME_SIGN_PFX, ZIGAME_SIGN_PASSWORD") != null);
    try std.testing.expect(std.mem.indexOf(u8, signed.text, "never ask for or handle a secret's value") != null);
    const signed_file = try session.project.readFile(allocator, workflow.relative_path, 1 << 20);
    defer allocator.free(signed_file);
    try std.testing.expect(std.mem.indexOf(u8, signed_file, "${{ secrets.ZIGAME_SIGN_PFX }}") != null);
    // Unsigned again, it names none.
    const unsigned = try reply(ctx, "{}");
    try std.testing.expect(std.mem.indexOf(u8, unsigned.text, "gh secret set") == null);

    // A workflow the person wrote stays theirs: the tool has no force.
    try session.project.writeFile(workflow.relative_path, "# my own release\n");
    const refused = try reply(ctx, "{\"force\":true}");
    const why = refused.isError() orelse return error.TestExpectedError;
    try std.testing.expect(std.mem.indexOf(u8, why, "ask before replacing it") != null);
    const kept = try session.project.readFile(allocator, workflow.relative_path, 1 << 16);
    defer allocator.free(kept);
    try std.testing.expectEqualStrings("# my own release\n", kept);
}

const Reply = struct {
    text: []const u8,
    failed: bool,

    fn isError(self: Reply) ?[]const u8 {
        return if (self.failed) self.text else null;
    }
};

fn reply(ctx: tools.Context, arguments_json: []const u8) !Reply {
    const arguments = try std.json.parseFromSlice(std.json.Value, ctx.arena, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    try tools.call(ctx, "write_publish_workflow", arguments.value.object, &out, &problem);
    const parsed = try std.json.parseFromSlice(std.json.Value, ctx.arena, document.written(), .{});
    const text = parsed.value.object.get("content").?.array.items[0].object.get("text").?.string;
    return .{ .text = text, .failed = parsed.value.object.get("isError") != null };
}
