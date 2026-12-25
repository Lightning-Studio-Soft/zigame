//! Tests for what `zigame check` says of `subtitles.json`
//! (`project/subtitle_check.zig`).
const std = @import("std");
const api = @import("../ops/api.zig");
const project_mod = @import("project.zig");
const subtitle_check = @import("subtitle_check.zig");

const allocator = std.testing.allocator;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Keeps what is said as `warn 3: …`, a line each.
const Said = struct {
    out: std.Io.Writer.Allocating,

    pub fn add(self: *Said, severity: api.Severity, path: ?[]const u8, line: ?u32, comptime what: []const u8, args: anytype) error{OutOfMemory}!void {
        std.debug.assert(std.mem.eql(u8, path.?, "subtitles.json"));
        self.write(severity, line, what, args) catch return error.OutOfMemory;
    }

    fn write(self: *Said, severity: api.Severity, line: ?u32, comptime what: []const u8, args: anytype) !void {
        try self.out.writer.print("{s}", .{@tagName(severity)});
        if (line) |number| try self.out.writer.print(" {d}", .{number});
        try self.out.writer.print(": " ++ what ++ "\n", args);
    }
};

fn expectSaid(bytes: ?[]const u8, wanted: []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    var project = try project_mod.Project.createWithOptions(allocator, root, "empty", "Voices", .{ .git = false });
    defer project.deinit();
    try project.writeFile("assets/gate.wav", "not a real recording");
    if (bytes) |text| try project.writeFile("subtitles.json", text);
    var said: Said = .{ .out = .init(allocator) };
    defer said.out.deinit();
    try subtitle_check.checkProject(allocator, &project, &said);
    try expectEqualStrings(wanted, said.out.written());
}

test "subtitle_check: a file that is right, and a project without one, have nothing to say" {
    try expectSaid(null, "");
    try expectSaid("{ \"speakers\": { \"Mira\": \"#ffd37a\" }, \"sounds\": { \"assets/gate.wav\": { \"speaker\": \"Mira\", \"text\": \"Open.\" } } }", "");
    // The file is there, by the short name a scene may have for it too.
    try expectSaid("{ \"sounds\": { \"gate.wav\": \"Open.\" } }", "");
}

test "subtitle_check: a comma too many is named with its line, a line that says nothing and a sound that is not there too" {
    try expectSaid("{\n  \"sounds\": {\n    \"assets/gate.wav\": \"Open.\",\n  }\n}", "err 4: not a JSON object of \"sounds\" and \"speakers\", so no sound has words\n");
    try expectSaid("[]", "err: not a JSON object of \"sounds\" and \"speakers\", so no sound has words\n");
    try expectSaid(
        "{ \"sounds\": { \"assets/gate.wav\": \"\", \"assets/later.wav\": \"[thunder]\" } }",
        "err: the sound \"assets/gate.wav\" has a line without words (\"text\")\n" ++
            "warn: \"assets/later.wav\" has words, and the project has no such sound\n",
    );
}

test "subtitle_check: a sound the engine makes for effects may have words" {
    try expectSaid("{ \"sounds\": { \"made:explosion\": \"[an explosion]\" } }", "");
    try expectSaid(
        "{ \"sounds\": { \"made:explosiom\": \"[an explosion]\" } }",
        "warn: \"assets/made:explosiom\" has words, and the project has no such sound\n",
    );
}
