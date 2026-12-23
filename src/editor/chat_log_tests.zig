//! The saved chat: what a person read is there again after the project closes
//! and opens, through the pane itself; `/clear` and a project nobody wrote in;
//! the bounds; and a stranger's file.
const std = @import("std");
const agent_mod = @import("../agent/agent.zig");
const session_mod = @import("agent_session.zig");
const ops = @import("../ops/ops.zig");
const png = @import("../image/png.zig");
const chat_log = @import("chat_log.zig");
const conversation = @import("conversation.zig");
const ChatPane = @import("chat_pane.zig").ChatPane;

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

/// A project that is opened and closed as the editor does it.
const Fixture = struct {
    tmp: testing.TmpDir,
    root: []u8,
    session: *ops.Session = undefined,
    agent: *session_mod.AgentSession = undefined,
    pane: ChatPane = undefined,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "fox" });
        errdefer allocator.free(root);
        var project = try ops.Project.createWithOptions(allocator, root, "empty", "Fox", .{ .git = false });
        project.deinit();
        var self: Fixture = .{ .tmp = tmp, .root = root };
        try self.open();
        return self;
    }

    fn open(self: *Fixture) !void {
        self.session = try ops.Session.open(allocator, io, self.root);
        errdefer self.session.deinit();
        self.agent = try session_mod.AgentSession.createWith(allocator, &self.session.project, .{ .provider = .claude }, .{
            .provider = .claude,
            .executable = try allocator.dupe(u8, "C:/fake/zigame-chat-log-test.exe"),
            .version = null,
            .install_hint = agent_mod.discover.installHint(.claude),
        });
        self.pane = .initLive(allocator, self.session, self.agent);
        self.pane.restoreChat();
    }

    fn close(self: *Fixture) void {
        self.pane.deinit();
        self.agent.destroy();
        self.session.deinit();
    }

    fn deinit(self: *Fixture) void {
        self.close();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn entries(self: *Fixture) []conversation.Entry {
        return self.pane.convo.entries.items;
    }
};

test "a project reopened shows what its chat showed: the words, the calls, the pictures and the checkpoints" {
    var f = try Fixture.init();
    defer f.deinit();
    const convo = &f.pane.convo;
    try convo.appendUser("Make a lantern \u{2014} \"warm\",\nplease.");
    try convo.appendAssistant("Done. See `scripts/lantern.lua`.");
    try convo.appendSystem("Playing.");
    try convo.appendAnswer("/help lamps", "### Lamps\n\n- **Where:** `/spawn` lamp");
    const rgba: [4 * 8 * 4]u8 = @splat(200);
    const picture = try png.encodeRgba(allocator, 8, 4, &rgba);
    defer allocator.free(picture);
    try f.pane.foldEventForTest(.{ .tool_use = .{ .id = "toolu_1", .name = "mcp__zigame__screenshot", .input_json = "{}" } });
    try f.pane.foldEventForTest(.{ .tool_result = .{ .tool_use_id = "toolu_1", .content = "taken", .is_error = false, .image = picture } });
    try f.pane.foldEventForTest(.{ .tool_use = .{ .id = "toolu_2", .name = "Bash", .input_json = "{\"command\":\"git status\"}" } });
    try convo.append(.{ .checkpoint = .{
        .label = "Turn 7 \u{b7} 2 files changed",
        .turn = 7,
        .files_changed = 2,
        .changes = .{ .headline = "Added Lantern", .lines = &.{.{ .kind = .added, .text = "+ Lantern" }} },
    } });
    // A card nobody answered belongs to the session that asked.
    try f.pane.foldEventForTest(.{ .permission_request = .{ .id = "req-1", .tool_name = "Bash", .input_json = "{}", .suggestions_json = "[]" } });
    f.pane.turn = 7;
    f.close();
    try f.open();

    var users: usize = 0;
    var tools: usize = 0;
    var pictures: usize = 0;
    var answers: usize = 0;
    for (f.entries()) |*entry| switch (entry.*) {
        .system => |note| if (note.answer) {
            answers += 1;
            try expectEqualStrings("/help lamps", note.question);
            try expectEqualStrings("### Lamps\n\n- **Where:** `/spawn` lamp", note.text);
        },
        .user => |user| {
            users += 1;
            try expectEqualStrings("Make a lantern \u{2014} \"warm\",\nplease.", user.text);
        },
        .assistant => |*reply| try expectEqualStrings("Done. See `scripts/lantern.lua`.", reply.shown()),
        .tool => |tool| {
            tools += 1;
            if (std.mem.eql(u8, tool.name, "Bash")) try expectEqual(conversation.ToolStatus.failed, tool.status) else {
                try expectEqual(conversation.ToolStatus.ok, tool.status);
                try expect(std.mem.endsWith(u8, tool.details, "taken"));
            }
        },
        .screenshot => pictures += 1,
        .checkpoint => |checkpoint| {
            try expectEqualStrings("Added Lantern", checkpoint.changes.headline);
            try expectEqualStrings("+ Lantern", checkpoint.changes.lines[0].text);
        },
        .approval => return error.AnOldCardAsksAgain,
        else => {},
    };
    try expectEqual(@as(usize, 1), users);
    try expectEqual(@as(usize, 2), tools);
    try expectEqual(@as(usize, 1), pictures);
    try expectEqual(@as(usize, 1), answers);
    try expectEqual(@as(u32, 7), f.pane.turn);

    // Opened and closed with nothing written: the same chat the next time.
    const count = f.entries().len;
    f.close();
    try f.open();
    try expectEqual(count, f.entries().len);

    // `/clear` empties it for good, its picture too.
    chat_log.forget(allocator, &f.session.project);
    f.pane.convo.clear();
    f.close();
    try f.open();
    try expectEqual(@as(usize, 0), f.entries().len);
    var kept = try std.Io.Dir.cwd().openDir(io, f.root, .{});
    defer kept.close(io);
    var folder = try kept.openDir(io, chat_log.pictures_dir, .{ .iterate = true });
    defer folder.close(io);
    var files = folder.iterate();
    try expect(try files.next(io) == null);
}

test "a project nobody wrote in saves no chat, and a long one keeps its newest entries" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.pane.convo.appendSystem("Claude Code \u{b7} MCP connected");
    f.pane.saveChat();
    try expect(!f.session.project.exists(chat_log.file));

    for (0..chat_log.max_entries + 50) |index| try f.pane.convo.appendUser(try f.pane.convo.ownFmt("message {d}", .{index}));
    // Cut in the middle of a character, never half of one kept.
    const long = try allocator.alloc(u8, chat_log.max_text_bytes + 3);
    defer allocator.free(long);
    for (long, 0..) |*byte, index| byte.* = "\u{2014}"[index % 3];
    try f.pane.convo.appendAssistant(long[0 .. long.len / 3 * 3]);
    f.close();
    try f.open();
    const entries = f.entries();
    try expectEqual(chat_log.max_entries + 1, entries.len);
    try expectEqualStrings(chat_log.cut_note, entries[0].system.text);
    try expectEqualStrings("message 51", entries[1].user.text);
    const reply = entries[entries.len - 1].assistant.text;
    try expect(reply.len > chat_log.max_text_bytes - 3 and std.unicode.utf8ValidateSlice(reply));
}

test "a stranger's saved chat reads what it can: no path, no half line, no other version" {
    var f = try Fixture.init();
    defer f.deinit();
    const project = &f.session.project;
    try project.writeFile(chat_log.file,
        \\{"zigame_chat":1,"turn":3,"later":true}
        \\{"is":"user","text":"hello"}
        \\{"is":"picture","text":"shot.png","name":"../../../../secret"}
        \\{"is":"picture","text":"gone.png","name":"0123456789abcdef"}
        \\{"is":"spell","text":"no such kind"}
        \\[[[[
        \\{"is":"tool"}
        \\{"is":"reply","text":"cut of
    );
    f.pane.restoreChat();
    const entries = f.entries();
    try expectEqual(@as(usize, 4), entries.len);
    try expectEqualStrings("hello", entries[0].user.text);
    try expectEqualStrings("shot.png", entries[1].system.text);
    try expectEqualStrings("gone.png", entries[2].system.text);
    try expect(entries[3] == .tool);

    f.pane.convo.clear();
    for ([_][]const u8{ "", "{}", "{\"zigame_chat\":2}\n{\"is\":\"user\",\"text\":\"x\"}", "\x00\xff" }) |bytes| {
        try project.writeFile(chat_log.file, bytes);
        f.pane.restoreChat();
        try expectEqual(@as(usize, 0), f.entries().len);
    }
}
