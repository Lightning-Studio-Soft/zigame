//! **`how_to` on a real project**: the tool
//! the agent calls, through the mailbox's ops. Besides the engine it answers
//! from the project's own scripts and prefabs, it is read-only, and its listing
//! asks the client to keep it loaded.
const std = @import("std");
const tools = @import("tools.zig");
const answer_budget = @import("answer_budget.zig");
const agent_api = @import("../agent/api.zig");
const ops_mod = @import("../ops/ops.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    root: []const u8 = "",
    session: *ops_mod.Session = undefined,
    arena: std.heap.ArenaAllocator,

    fn start(self: *Fixture) !void {
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .arena = .init(allocator) };
        self.root = self.buffer[0..try self.tmp.dir.realPath(std.testing.io, &self.buffer)];
        var project = try ops_mod.Project.createWithOptions(allocator, self.root, "platformer", "proj", .{ .git = false });
        project.deinit();
        self.session = try ops_mod.Session.open(allocator, std.testing.io, self.root);
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    /// The tool's text, and whether it was an error.
    fn ask(self: *Fixture, arguments_json: []const u8) !struct { []const u8, bool } {
        const arena = self.arena.allocator();
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        var problem: []const u8 = "";
        const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = self.session.agentOps(), .project_dir = self.root };
        try tools.call(ctx, "how_to", arguments.object, &out, &problem);
        const reply = (try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{})).object;
        return .{ reply.get("content").?.array.items[0].object.get("text").?.string, reply.get("isError") != null };
    }
};

fn says(text: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, text, needle) != null) return;
    std.debug.print("\"{s}\" is not in:\n{s}\n", .{ needle, text });
    return error.NotSaid;
}

test "the how_to tool answers from the engine and from the project's own files" {
    var fixture: Fixture = undefined;
    try fixture.start();
    defer fixture.deinit();
    const door, const door_failed = try fixture.ask("{\"about\":\"make a door open when the player is near\"}");
    try expect(!door_failed);
    try expect(door.len <= answer_budget.ceiling);
    try says(door, "component Door");
    try says(door, "speed");

    // A script written after the first question is there for the next one.
    try fixture.tmp.dir.createDirPath(std.testing.io, "scripts");
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "scripts/lantern_keeper.lua", .data =
        \\-- The lantern keeper walks the wharf and lights every lantern he passes.
        \\function on_start(self) end
        \\function light_lantern(self, lantern) end
    });
    const keeper, _ = try fixture.ask("{\"about\":\"who lights the lanterns on the wharf\"}");
    try says(keeper, "scripts/lantern_keeper.lua");
    try says(keeper, "lights every lantern he passes");

    // So is what somebody says in a conversation of the game's own.
    try fixture.tmp.dir.createDirPath(std.testing.io, "talks");
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "talks/ferryman.talk.json", .data =
        \\{ "speakers": [ { "id": "ferryman", "name": "The ferryman" } ],
        \\  "lines": [ { "who": "ferryman", "say": "Two coins for the crossing, and mind the wet boards." } ] }
    });
    const ferry, _ = try fixture.ask("{\"about\":\"what the ferryman wants for the crossing\"}");
    try says(ferry, "talks/ferryman.talk.json");
    try says(ferry, "mind the wet boards");

    const empty, const empty_failed = try fixture.ask("{\"about\":\"  \"}");
    try expect(!empty_failed);
    try says(empty, "Ask how to do something in plain words");
}

test "the how_to tool answers what a person asks about zigame itself, and repeats what they said to an offer" {
    var fixture: Fixture = undefined;
    try fixture.start();
    defer fixture.deinit();
    const sell, const sell_failed = try fixture.ask("{\"about\":\"can i sell my game\"}");
    try expect(!sell_failed);
    try expect(std.mem.startsWith(u8, sell, "1. Selling your game"));

    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "DESIGN.md", .data = "# Proj\n\n## Decisions\n\n- Tripo: no\n" });
    const photo, _ = try fixture.ask("{\"about\":\"can it make a 3d model from a photo\"}");
    try expect(photo.len <= answer_budget.ceiling);
    try says(photo, "Where: Settings → Art tools");
    try says(photo, "don't offer it");
}

test "the how_to tool is read-only, takes no prompt, and asks the client to keep it loaded" {
    const listed_free = for (agent_api.engine_tool_names) |name| {
        if (std.mem.endsWith(u8, name, "how_to")) break true;
    } else false;
    try expect(listed_free);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    try tools.writeToolList(&out);
    const listed = try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
    var loaded: usize = 0;
    for (listed.array.items) |entry| {
        const meta = entry.object.get("_meta") orelse continue;
        const always = meta.object.get("anthropic/alwaysLoad") orelse continue;
        try expect(always.bool);
        try std.testing.expectEqualStrings("how_to", entry.object.get("name").?.string);
        try std.testing.expectEqual(true, entry.object.get("annotations").?.object.get("readOnlyHint").?.bool);
        loaded += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), loaded);
}
