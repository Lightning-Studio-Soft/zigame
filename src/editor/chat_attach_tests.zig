//! **The composer's paperclip** (`chat_attach.zig`) on the live chat pane:
//! a click asks the file picker, what is picked lands in the message as
//! paths, and a picker that cannot open is said in the chat. The opener is
//! the test's: no dialog ever opens (AGENTS.md rule 5).
const std = @import("std");
const agent_mod = @import("../agent/agent.zig");
const session_mod = @import("agent_session.zig");
const ops = @import("../ops/ops.zig");
const chat_pane = @import("chat_pane.zig");
const chat_attach = @import("chat_attach.zig");
const harness_mod = @import("pane_test_harness.zig");
const Context = @import("context.zig").Context;

const ChatPane = chat_pane.ChatPane;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The picker a test stands in: counts the asks and answers what it was told.
const FakePicker = struct {
    asked: usize = 0,
    can_open: bool = true,

    fn opener(self: *FakePicker) chat_attach.Opener {
        return .{ .ctx = self, .open = open };
    }

    fn open(ctx: ?*anyopaque, _: *Context) bool {
        const self: *FakePicker = @ptrCast(@alignCast(ctx.?));
        self.asked += 1;
        return self.can_open;
    }
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *ops.Session,
    agent: *session_mod.AgentSession,
    pane: ChatPane,
    picker: FakePicker = .{},
    ctx: Context = .{ .window = undefined, .now = 1, .dt = 0.016, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

    fn create() !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "clip" });
        defer allocator.free(root);
        var project = try ops.Project.createWithOptions(allocator, root, "empty", "Clip", .{ .git = false });
        project.deinit();
        const session = try ops.Session.open(allocator, io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        var discoveries: [session_mod.provider_count]agent_mod.Discovery = undefined;
        inline for (comptime std.enums.values(agent_mod.Provider), 0..) |provider, index| discoveries[index] = .{
            .provider = provider,
            .executable = if (provider == .claude) try allocator.dupe(u8, "C:/fake/zigame-attach-test.exe") else null,
            .version = null,
            .install_hint = agent_mod.discover.installHint(provider),
        };
        const agent = try session_mod.AgentSession.createWithAll(allocator, &session.project, .{ .provider = .claude }, discoveries);
        errdefer agent.destroy();
        // Ready, so the composer is drawn (a stopped agent shows "Restart agent").
        agent.status = .ready;
        self.* = .{ .tmp = tmp, .session = session, .agent = agent, .pane = ChatPane.initLive(allocator, session, agent) };
        self.pane.attach_opener = self.picker.opener();
        return self;
    }

    fn destroy(self: *Fixture) void {
        self.pane.deinit();
        self.agent.destroy();
        self.session.deinit();
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    pub fn draw(self: *Fixture) void {
        self.ctx.text_input_active = false;
        self.pane.draw(&self.ctx);
    }

    fn composerText(self: *const Fixture) []const u8 {
        return std.mem.sliceTo(&self.pane.composer_buffer, 0);
    }

    fn lastSystem(self: *Fixture) []const u8 {
        var index = self.pane.convo.entries.items.len;
        while (index > 0) {
            index -= 1;
            switch (self.pane.convo.entries.items[index]) {
                .system => |system| return system.text,
                else => {},
            }
        }
        return "";
    }
};

fn clickPaperclip(harness: *harness_mod.Harness, fixture: *Fixture) !void {
    try harness.settle(fixture, 4);
    // A tag is looked up inside a frame (dvui keeps last frame's rects).
    try harness.open();
    errdefer harness.close() catch {};
    try harness.moveToTag(chat_pane.attach_tag);
    try harness.press();
    try harness.release();
    fixture.draw();
    try harness.close();
    try harness.settle(fixture, 2);
}

test "the paperclip asks the file picker, and the picked files go into the message as paths" {
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    const fixture = try Fixture.create();
    defer fixture.destroy();

    try clickPaperclip(&harness, fixture);
    try expectEqual(@as(usize, 1), fixture.picker.asked);
    try expect(fixture.pane.attach_waiting);

    // The picker answers on its own thread: one file in the project, one
    // outside it with a space in its name.
    var inside_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const inside = try std.fmt.bufPrint(&inside_buffer, "{s}{c}notes{c}plan.md", .{ fixture.session.project.root, std.fs.path.sep, std.fs.path.sep });
    chat_attach.Picked.deliver(&.{ inside, "/home/someone/Pictures/my shot.png" });
    try harness.settle(fixture, 2);
    try expect(!fixture.pane.attach_waiting);
    try expect(std.mem.indexOf(u8, fixture.composerText(), "notes" ++ std.fs.path.sep_str ++ "plan.md") != null);
    try expect(std.mem.indexOf(u8, fixture.composerText(), "\"/home/someone/Pictures/my shot.png\"") != null);
    try expect(std.mem.indexOf(u8, fixture.composerText(), fixture.session.project.root) == null);
}

test "a picker that cannot open is said in the chat, with what to do instead" {
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    const fixture = try Fixture.create();
    defer fixture.destroy();
    fixture.picker.can_open = false;
    try clickPaperclip(&harness, fixture);
    try expectEqual(@as(usize, 1), fixture.picker.asked);
    try expectEqualStrings(chat_attach.no_picker_note, fixture.lastSystem());

    // One that opened and then failed (no portal, no zenity) says the same.
    fixture.picker.can_open = true;
    try clickPaperclip(&harness, fixture);
    chat_attach.Picked.fail();
    try harness.settle(fixture, 2);
    try expectEqual(@as(usize, 2), fixture.picker.asked);
    try expect(!fixture.pane.attach_waiting);
    try expectEqualStrings(chat_attach.no_picker_note, fixture.lastSystem());
    // A cancel adds nothing.
    try clickPaperclip(&harness, fixture);
    chat_attach.Picked.deliver(&.{});
    try harness.settle(fixture, 2);
    try expectEqualStrings("", fixture.composerText());
}

test "a picked path is shown relative to the project, and quoted when it has a space" {
    var buffer: [256]u8 = undefined;
    try expectEqualStrings("assets/a.png", chat_attach.shownPath(&buffer, "/p/game", "/p/game/assets/a.png"));
    try expectEqualStrings("/p/gamer/a.png", chat_attach.shownPath(&buffer, "/p/game", "/p/gamer/a.png"));
    try expectEqualStrings("\"/tmp/my file.txt\"", chat_attach.shownPath(&buffer, "/p/game", "/tmp/my file.txt"));
    try expectEqualStrings("notes\\a.md", chat_attach.shownPath(&buffer, "C:\\p", "C:\\p\\notes\\a.md"));
}
