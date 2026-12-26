//! `remove_file`: a file nothing uses goes and Undo brings back what the person
//! had; one that is used, or is the person's, stays and the answer says why.
const std = @import("std");
const api = @import("api.zig");
const edit_trail_ops = @import("edit_trail_ops.zig");
const ops_mod = @import("ops.zig");
const remove_file_ops = @import("remove_file_ops.zig");
const git_process = @import("../util/git_process.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    session: *Session,

    /// An empty project with its scene open. With `history`, one that Git keeps,
    /// or `error.SkipZigTest` where there is no Git to keep it.
    fn init(history: bool) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const root = try std.fs.path.join(arena.allocator(), &.{ try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena.allocator()), "game" });
        var project = try Project.createWithOptions(allocator, root, "empty", "Game", .{ .git = history });
        project.deinit();
        if (history and (try output(arena.allocator(), root, &.{ "git", "rev-parse", "HEAD" })).len == 0) return error.SkipZigTest;
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .arena = arena, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn git(self: *Fixture, argv: []const []const u8) ![]const u8 {
        return output(self.arena.allocator(), self.session.project.root, argv);
    }

    /// What a `git` command printed, "" when it failed.
    fn output(arena: std.mem.Allocator, root: []const u8, argv: []const []const u8) ![]const u8 {
        const ran = git_process.run(arena, std.testing.io, root, argv) catch return "";
        return if (ran.term.success()) std.mem.trim(u8, ran.stdout, " \r\n") else "";
    }

    fn write(self: *Fixture, path: []const u8, text: []const u8) !void {
        try self.session.project.writeFile(path, text);
    }

    fn read(self: *Fixture, path: []const u8) ![]const u8 {
        return self.session.project.readFile(self.arena.allocator(), path, 1 << 20);
    }

    /// The answer; it is the fixture's.
    fn remove(self: *Fixture, path: []const u8) !api.RemovedFile {
        return self.session.ops().removeFile(self.arena.allocator(), .{ .path = path });
    }

    fn checkpoint(self: *Fixture, summary: []const u8) !void {
        const done = try self.session.ops().checkpoint(self.arena.allocator(), .{ .summary = summary });
        try expect(done.commit.len > 0);
    }

    fn undo(self: *Fixture) !void {
        _ = try self.session.undoLastCheckpoint(self.arena.allocator());
    }

    /// One Undo, which takes back the checkpoint `caption` names.
    fn undoOf(self: *Fixture, caption: []const u8) !void {
        const undone = try self.session.undoLastCheckpoint(self.arena.allocator());
        try expectEqualStrings(caption, undone.caption());
    }

    fn redoOf(self: *Fixture, caption: []const u8) !void {
        const redone = try self.session.redoLastUndo(self.arena.allocator());
        try expectEqualStrings(caption, redone.caption());
    }

    /// The agent takes a file away: by its own door, in a host that tells the
    /// edit trail when the agent acts, as the editor does.
    fn agentRemoves(self: *Fixture, path: []const u8) !api.RemovedFile {
        const trail = &self.session.edit_trail;
        const window = trail.agentBegin(0, edit_trail_ops.nowMs(std.testing.io));
        defer trail.agentEnd(window, edit_trail_ops.nowMs(std.testing.io));
        const removed = try self.session.agentOps().removeFile(self.arena.allocator(), .{ .path = path });
        try expectEqualStrings("", removed.refused);
        try expect(!self.session.project.exists(path));
        return removed;
    }

    /// The person puts a file into the folder while the agent works.
    fn drop(self: *Fixture, path: []const u8, text: []const u8) !void {
        try self.write(path, text);
        self.session.edit_trail.noteFile(edit_trail_ops.nowMs(std.testing.io) - 60_000, path, .created);
        self.session.edit_trail.settle(std.math.maxInt(i64));
    }

    /// The whole project as the last commit has it, with nothing else about.
    fn tree(self: *Fixture) ![]const u8 {
        try expectEqualStrings("", try self.git(&.{ "git", "status", "--porcelain" }));
        return self.git(&.{ "git", "rev-parse", "HEAD^{tree}" });
    }

    fn expectSays(self: *Fixture, removed: *const api.RemovedFile, words: []const u8) !void {
        var said: std.Io.Writer.Allocating = .init(self.arena.allocator());
        try removed.say(&said.writer);
        try expectEqualStrings(words, said.written());
    }

    /// Refused with `words` in the answer, and the file still there.
    fn expectStays(self: *Fixture, path: []const u8, words: []const u8) !void {
        const there = self.session.project.exists(path);
        const answer = try self.remove(path);
        if (std.mem.indexOf(u8, answer.refused, words) == null) {
            std.debug.print("{s}\n  expected \"{s}\" in \"{s}\"\n", .{ path, words, answer.refused });
            return error.OtherWords;
        }
        try expectEqual(there, self.session.project.exists(path));
    }
};

const old_screen = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 1, \"name\": \"Game Over\", \"components\": {\"Screen\": {\"name\": \"game_over\"}}}]}\n";

test "a screen nothing lists any more goes, and Undo of the turn brings it back as it was" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    try fixture.write("ui/game_over.json", old_screen);
    try fixture.write("ui/win.json", "{\"zigame_scene\": 1, \"entities\": []}\n");
    _ = try fixture.session.ops().spawn(.{ .name = "Game", .components_json = "{\"Screens\": {\"screens\": [{\"name\": \"win\"}]}}" });
    try fixture.checkpoint("made the screens");

    const removed = try fixture.remove("ui/game_over.json");
    try expectEqualStrings("", removed.refused);
    try expectEqualStrings("ui/game_over.json", removed.path);
    try expectEqual(@as(u64, old_screen.len), removed.bytes);
    // The last commit had it already.
    try expect(!removed.kept_first);
    try expect(!fixture.session.project.exists("ui/game_over.json"));
    try fixture.expectStays("ui/win.json", "ui/win.json is used by scenes/main.json (Game). Change that first.");

    try fixture.checkpoint("cleaned up");
    try expectEqualStrings("D\tui/game_over.json", try fixture.git(&.{ "git", "show", "--name-status", "--format=", "HEAD" }));
    try fixture.undo();
    try expectEqualStrings(old_screen, try fixture.read("ui/game_over.json"));
}

test "a file no checkpoint has yet is committed as it is first, alone, so Undo has it" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    try fixture.write("scripts/old.lua", "return 1\n");
    try fixture.checkpoint("made a script");

    // One changed since, one no checkpoint ever had.
    for ([_][2][]const u8{ .{ "scripts/old.lua", "return 2\n" }, .{ "scripts/new.lua", "return 3\n" } }) |file| {
        try fixture.write(file[0], file[1]);
        // Other work of the same turn stays out of the commit that keeps it.
        try fixture.write("scripts/more.lua", "return 4\n");
        const removed = try fixture.remove(file[0]);
        try expectEqualStrings("", removed.refused);
        try expect(removed.kept_first);
        const subject = try std.fmt.allocPrint(fixture.arena.allocator(), "edit: Kept {s} before removing it\n\n{s}", .{ file[0], file[0] });
        try expectEqualStrings(subject, try fixture.git(&.{ "git", "show", "--name-only", "--format=%s", "HEAD" }));
        try fixture.checkpoint("cleaned up");
        try fixture.undo();
        try expectEqualStrings(file[1], try fixture.read(file[0]));
    }
}

test "one Undo gives back the project before the turn, whatever the agent made and took away in it" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    try fixture.write("ui/shop.json", old_screen);
    try fixture.checkpoint("the shop");
    const before = try fixture.tree();

    // One turn: the shop half rewritten, a picture tried and a script made; then
    // the first two go again.
    const half = "{\"zigame_scene\": 1, \"entities\": []}";
    try fixture.write("ui/shop.json", half);
    try fixture.write("assets/try.png", "a try");
    try fixture.write("scripts/new.lua", "return 1\n");
    const shop = try fixture.agentRemoves("ui/shop.json");
    try expect(shop.kept_first and shop.own_work);
    try fixture.expectSays(&shop, "Removed ui/shop.json (35 bytes). Nothing used it. Git keeps this version; Undo goes back to before this turn.");
    _ = try fixture.agentRemoves("assets/try.png");
    try fixture.checkpoint("the shop is gone");
    const after = try fixture.tree();
    // Nothing is lost: Git has the half-written one.
    try expectEqualStrings(half, try fixture.git(&.{ "git", "show", "HEAD~2:ui/shop.json" }));

    try fixture.undoOf("the shop is gone");
    try expectEqualStrings(before, try fixture.tree());
    try fixture.redoOf("the shop is gone");
    try expectEqualStrings(after, try fixture.tree());
    try fixture.undoOf("the shop is gone");
    try expectEqualStrings(before, try fixture.tree());
    // The next step is the turn before, not one of the copies.
    try fixture.undoOf("the shop");
    try expect(!fixture.session.project.exists("ui/shop.json"));
}

test "a file the person put there comes back with Undo as it was, and stays at the next one" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    const credits = "{\"credits\": [{\"path\": \"assets/dawn.wav\", \"license\": \"CC0\"}]}";
    try fixture.write("credits.json", credits);
    try fixture.write("scripts/keep.lua", "return 1\n");
    try fixture.checkpoint("turn one");

    try fixture.drop("assets/mine.wav", "my only copy");
    // The agent writes its settings and a credit, then takes the file for a
    // leftover of its own.
    try fixture.write("assets/mine.wav.import.json", "{\"loop\": true}");
    try fixture.write("credits.json", "{\"credits\": [{\"path\": \"assets/dawn.wav\", \"license\": \"CC0\"}, {\"path\": \"assets/mine.wav\", \"license\": \"CC0\"}]}");
    const removed = try fixture.agentRemoves("assets/mine.wav");
    try expect(removed.kept_first and !removed.own_work);
    try fixture.expectSays(&removed, "Removed assets/mine.wav (12 bytes), and with it assets/mine.wav.import.json. Nothing used it. Undo brings it back.");
    try fixture.write("scripts/more.lua", "return 2\n");
    try fixture.checkpoint("turn two");

    try fixture.undoOf("turn two");
    try expectEqualStrings("my only copy", try fixture.read("assets/mine.wav"));
    try expectEqualStrings("{\"loop\": true}", try fixture.read("assets/mine.wav.import.json"));
    try expectEqualStrings(credits, try fixture.read("credits.json"));
    try expect(!fixture.session.project.exists("scripts/more.lua"));
    try fixture.undoOf("turn one");
    try expectEqualStrings("my only copy", try fixture.read("assets/mine.wav"));
    try expect(!fixture.session.project.exists("scripts/keep.lua"));
    try fixture.redoOf("turn one");
    try fixture.redoOf("turn two");
    try expect(!fixture.session.project.exists("assets/mine.wav"));
    try expect(fixture.session.project.exists("scripts/more.lua"));
}

test "Undo goes on to the turn that made a file the person changed and took away later" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    try fixture.write("notes.txt", "one\n");
    try fixture.checkpoint("turn one");
    try fixture.write("notes.txt", "two\n");
    try expect((try fixture.remove("notes.txt")).kept_first);
    try fixture.checkpoint("no notes");

    try fixture.undoOf("no notes");
    try expectEqualStrings("two\n", try fixture.read("notes.txt"));
    // What they had is in the way of the older one: the two go back together.
    try fixture.undoOf("turn one");
    try expect(!fixture.session.project.exists("notes.txt"));
    try fixture.redoOf("turn one");
    try expectEqualStrings("two\n", try fixture.read("notes.txt"));
    try fixture.redoOf("no notes");
    try expect(!fixture.session.project.exists("notes.txt"));
}

/// A turn in which the agent made and removed a file, the person wrote it
/// again, and the agent removed that too; and made one that stays.
fn removedTwice(fixture: *Fixture) !void {
    try fixture.write("scripts/note.lua", "return 'the agent'\n");
    try expect((try fixture.agentRemoves("scripts/note.lua")).own_work);
    try fixture.drop("scripts/note.lua", "return 'the person'\n");
    try expect(!(try fixture.agentRemoves("scripts/note.lua")).own_work);
    try fixture.write("scripts/other.lua", "return 1\n");
}

test "a turn goes back in which somebody wrote a file again that the agent had made and removed" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    try removedTwice(&fixture);
    try fixture.checkpoint("the turn");
    const after = try fixture.tree();
    for (0..2) |_| {
        try fixture.undoOf("the turn");
        _ = try fixture.tree();
        try expectEqualStrings("return 'the person'\n", try fixture.read("scripts/note.lua"));
        try expect(!fixture.session.project.exists("scripts/other.lua"));
        try fixture.redoOf("the turn");
        try expectEqualStrings(after, try fixture.tree());
    }
}

test "such a turn goes back under a file that was changed and taken away after it" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    try fixture.write("scripts/keep.lua", "return 0\n");
    try fixture.checkpoint("before");
    const before = try fixture.tree();
    try removedTwice(&fixture);
    // The agent's own, gone and back as it was: only its copy has it.
    try fixture.write("scripts/same.lua", "return 2\n");
    _ = try fixture.agentRemoves("scripts/same.lua");
    try fixture.write("scripts/same.lua", "return 2\n");
    try fixture.checkpoint("the turn");
    try fixture.write("scripts/other.lua", "return 'changed'\n");
    try expect((try fixture.remove("scripts/other.lua")).kept_first);
    try fixture.checkpoint("no other");
    try fixture.undoOf("no other");
    try expectEqualStrings("return 'changed'\n", try fixture.read("scripts/other.lua"));

    // An edit the history does not have is never written over.
    try fixture.write("scripts/same.lua", "return 'mine'\n");
    try std.testing.expectError(error.GitFailed, fixture.session.undoLastCheckpoint(fixture.arena.allocator()));
    try expectEqualStrings("M scripts/same.lua", try fixture.git(&.{ "git", "status", "--porcelain" }));
    try expectEqualStrings("return 'mine'\n", try fixture.read("scripts/same.lua"));
    try fixture.write("scripts/same.lua", "return 2\n");

    try fixture.undoOf("the turn");
    try expectEqualStrings("return 'the person'\n", try fixture.read("scripts/note.lua"));
    // Nothing else is left of it.
    try std.Io.Dir.cwd().deleteFile(std.testing.io, try fixture.session.project.resolve(fixture.arena.allocator(), "scripts/note.lua"));
    try fixture.checkpoint("no note");
    try expectEqualStrings(before, try fixture.tree());
}

test "the person's file comes back with its credit, whichever of two credited files the agent removed first" {
    for ([_]bool{ true, false }) |is_agents_first| {
        var fixture = try Fixture.init(true);
        defer fixture.deinit();
        const agents = "{\"path\": \"assets/agents.png\", \"license\": \"CC0\"}";
        const persons = "{\"path\": \"assets/persons.png\", \"license\": \"CC0\"}";
        try fixture.write("assets/agents.png", "a try");
        try fixture.write("credits.json", "{\"credits\": [" ++ agents ++ "]}");
        if (is_agents_first) _ = try fixture.agentRemoves("assets/agents.png");
        try fixture.drop("assets/persons.png", "my only copy");
        const list = if (is_agents_first) "{\"credits\": [" ++ persons ++ "]}" else "{\"credits\": [" ++ agents ++ ", " ++ persons ++ "]}";
        try fixture.drop("credits.json", list);
        _ = try fixture.agentRemoves("assets/persons.png");
        if (!is_agents_first) _ = try fixture.agentRemoves("assets/agents.png");
        try fixture.checkpoint("the turn");

        try fixture.undoOf("the turn");
        try expectEqualStrings("my only copy", try fixture.read("assets/persons.png"));
        try expectEqualStrings(list, try fixture.read("credits.json"));
        try expect(!fixture.session.project.exists("assets/agents.png"));
        _ = try fixture.tree();
    }
}

test "a turn that changed nothing in the end is one step of Undo, there and back" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    try fixture.write("scripts/keep.lua", "return 1\n");
    try fixture.checkpoint("before");
    const before = try fixture.tree();
    try fixture.write("assets/try.png", "a try");
    _ = try fixture.agentRemoves("assets/try.png");
    try fixture.checkpoint("nothing came of it");
    try expectEqualStrings(before, try fixture.tree());
    for (0..2) |_| {
        try fixture.undoOf("nothing came of it");
        try expectEqualStrings(before, try fixture.tree());
        try fixture.redoOf("nothing came of it");
        try expectEqualStrings(before, try fixture.tree());
    }

    // Taken away and made again the same: the copy holds all of it, and the
    // turn is a step to undo even so.
    try fixture.write("scripts/new.lua", "return 2\n");
    _ = try fixture.agentRemoves("scripts/new.lua");
    try fixture.write("scripts/new.lua", "return 2\n");
    try fixture.checkpoint("made a script");
    try fixture.undoOf("made a script");
    try expectEqualStrings(before, try fixture.tree());
    try fixture.undoOf("nothing came of it");
    try fixture.undoOf("before");
    try expect(!fixture.session.project.exists("scripts/keep.lua"));
}

test "an Undo that Git cannot do leaves the project as it was, the person's staged work too" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    try fixture.write("ui/shop.json", old_screen);
    try fixture.checkpoint("the shop");
    try fixture.write("ui/shop.json", "{\"zigame_scene\": 1, \"entities\": []}");
    _ = try fixture.agentRemoves("ui/shop.json");
    try fixture.checkpoint("the shop is gone");

    // Staged by hand, in a terminal.
    try fixture.write("mine.txt", "staged");
    _ = try fixture.git(&.{ "git", "add", "mine.txt" });
    try std.testing.expectError(error.GitFailed, fixture.session.undoLastCheckpoint(fixture.arena.allocator()));
    try expectEqualStrings("A  mine.txt", try fixture.git(&.{ "git", "status", "--porcelain" }));
    _ = try fixture.git(&.{ "git", "reset", "-q" });
    // A file of theirs is where the removed one was.
    try fixture.write("ui/shop.json", "theirs");
    try std.testing.expectError(error.FileInTheWay, fixture.session.undoLastCheckpoint(fixture.arena.allocator()));
    try expectEqualStrings("theirs", try fixture.read("ui/shop.json"));
    try expectEqualStrings("staged", try fixture.read("mine.txt"));
    // Out of the way, and it goes.
    try std.Io.Dir.cwd().deleteFile(std.testing.io, try fixture.session.project.resolve(fixture.arena.allocator(), "ui/shop.json"));
    try fixture.undoOf("the shop is gone");
    try expectEqualStrings(old_screen, try fixture.read("ui/shop.json"));
    try expectEqualStrings("staged", try fixture.read("mine.txt"));
}

test "a file is used by the scene as it is open, not as it was saved" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    try fixture.write("assets/models/fox.glb", "glTF");
    try fixture.write("assets/models/cat.glb", "glTF");
    const ops = fixture.session.ops();
    const cat = try ops.spawn(.{ .name = "Cat", .components_json = "{\"MeshRenderer\": {\"mesh\": \"assets/models/cat.glb\"}}" });
    try ops.saveScene("scenes/main.json");
    // Not saved yet: the fox came, the cat went.
    _ = try ops.spawn(.{ .name = "Fox", .components_json = "{\"MeshRenderer\": {\"mesh\": \"assets/models/fox.glb\"}}" });
    try ops.destroy(cat);

    try fixture.expectStays("assets/models/fox.glb", "assets/models/fox.glb is used by scenes/main.json (Fox). Change that first.");
    try expectEqualStrings("", (try fixture.remove("assets/models/cat.glb")).refused);
}

test "a sound's settings, recipe and credit go with it, and come back with it" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    const credits = "{\"credits\": [{\"path\": \"assets/dusk.wav\", \"license\": \"CC0\"}, {\"path\": \"assets/dawn.wav\", \"license\": \"CC0\"}]}";
    try fixture.write("assets/dusk.wav", "RIFF");
    try fixture.write("assets/dawn.wav", "RIFF");
    try fixture.write("assets/dusk.wav.import.json", "{\"loop\": true}");
    try fixture.write("assets/dusk.wav.recipe.json", "{}");
    try fixture.write("credits.json", credits);

    const removed = try fixture.remove("assets/dusk.wav");
    try expectEqualStrings("", removed.refused);
    try expectEqual(@as(usize, 2), removed.with.len);
    for ([_][]const u8{ "assets/dusk.wav", "assets/dusk.wav.import.json", "assets/dusk.wav.recipe.json" }) |path| try expect(!fixture.session.project.exists(path));
    const left = try fixture.read("credits.json");
    try expect(std.mem.indexOf(u8, left, "dusk") == null and std.mem.indexOf(u8, left, "dawn") != null);
    try fixture.expectSays(&removed, "Removed assets/dusk.wav (4 bytes), and with it assets/dusk.wav.import.json, assets/dusk.wav.recipe.json. Nothing used it. Undo brings it back.");

    try fixture.checkpoint("cleaned up");
    try fixture.undo();
    try expectEqualStrings("{\"loop\": true}", try fixture.read("assets/dusk.wav.import.json"));
    try expectEqualStrings(credits, try fixture.read("credits.json"));
}

test "a character's body, its poses and the clips it borrows go with its model, but not a body another falls with" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    const hero = "assets/models/hero.glb";
    const own = [_][]const u8{ hero ++ ".body.json", hero ++ ".clips.json", hero ++ ".import.json", hero ++ ".poses.json" };
    try fixture.write(hero, "glTF");
    try fixture.write("assets/models/twin.glb", "glTF");
    for (own) |file| try fixture.write(file, "{}");
    try fixture.checkpoint("the hero, his twin and all that is beside him");
    // Alone each of them is the model's.
    for (own) |file| try fixture.expectStays(file, "is used by " ++ hero);

    const twin = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 1, \"name\": \"Twin\", \"components\": {\"MeshRenderer\": {\"mesh\": \"assets/models/twin.glb\"}, \"Ragdoll\": {\"body\": \"" ++ own[0] ++ "\"}}}]}";
    try fixture.write("scenes/twin.json", twin);
    const first = try fixture.remove(hero);
    try expectEqualStrings("", first.refused);
    try expectEqual(own.len - 1, first.with.len);
    try expect(fixture.session.project.exists(own[0]));
    for (own[1..]) |file| try expect(!fixture.session.project.exists(file));
    try fixture.expectStays(own[0], own[0] ++ " is used by scenes/twin.json (Twin)");

    try fixture.checkpoint("tidied");
    try fixture.undo();
    try fixture.write("scenes/twin.json", "{\"zigame_scene\": 1, \"entities\": []}");
    const second = try fixture.remove(hero);
    try expectEqualStrings("", second.refused);
    for (own) |file| {
        errdefer std.debug.print("{s} did not go with it\n", .{file});
        try expect(!fixture.session.project.exists(file));
    }
    try expectEqual(own.len, second.with.len);
}

test "what is outside, the person's, or zigame's own stays, whoever uses it" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    try fixture.write("scenes/level2.json", "{\"zigame_scene\": 1, \"entities\": []}");
    try fixture.write("tests/play.lua", "return {}\n");
    try fixture.write("assets/fonts/Lilita/OFL.txt", "SIL OPEN FONT LICENSE");
    try fixture.write("art/tripo/budget.json", "{}");
    const outside = try std.fs.path.join(fixture.arena.allocator(), &.{ std.fs.path.dirname(fixture.session.project.root).?, "outside.txt" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = outside, .data = "theirs" });

    try fixture.expectStays("project.json", "project.json stays, because it is what makes the folder a game.");
    try fixture.expectStays("scenes/level2.json", "scenes/level2.json stays, because a scene is the person's to delete (/scenes).");
    try fixture.expectStays("tests/play.lua", "a play test is fixed, or the person deletes it");
    try fixture.expectStays("assets/fonts/Lilita/OFL.txt", "it is the licence of the files beside it");
    try fixture.expectStays("art/tripo/budget.json", "cost credits");
    try fixture.expectStays(".gitignore", ".gitignore stays");
    try fixture.expectStays("ui/../project.json", "is not a file of this project");
    for ([_][]const u8{ "../outside.txt", outside, "", ".", "/" }) |path| try fixture.expectStays(path, "is not a file of this project");
    try std.Io.Dir.cwd().access(std.testing.io, outside, .{});
    try fixture.expectStays("assets/fonts", "assets/fonts is a folder: name one file.");
    try fixture.expectStays("ui/nothing.json", "there is no ui/nothing.json.");
    // Its own path, whole, is a file of the project like any other.
    try fixture.write("notes.txt", "old");
    const whole = try fixture.session.project.resolve(fixture.arena.allocator(), "notes.txt");
    try expectEqualStrings("notes.txt", (try fixture.remove(whole)).path);
}

test "a file Undo could not bring back stays: one Git leaves out, a project without Git" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    try fixture.write(".gitignore", ".zigame/\n*.log\n");
    try fixture.write("run.log", "old");
    try fixture.expectStays("run.log", "Git leaves run.log out (.gitignore), so Undo could not bring it back");

    var plain = try Fixture.init(false);
    defer plain.deinit();
    try plain.write("notes.txt", "old");
    try plain.expectStays("notes.txt", "this project has no Git history");
}

test "a name in another case is the same file where the disk says so, and else a file of its own" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    const screen = "{\"zigame_scene\": 1, \"entities\": []}\n";
    try fixture.write("ui/win.json", screen);
    try fixture.checkpoint("made");
    if (fixture.session.project.exists("UI/win.json")) {
        const removed = try fixture.remove("UI/win.json");
        try expectEqualStrings("", removed.refused);
        try expectEqualStrings("ui/win.json", removed.path);
        return;
    }
    try fixture.write(".gitignore", ".zigame/\n/UI/\n");
    try fixture.write("UI/win.json", "only here\n");
    try fixture.expectStays("UI/win.json", "Git leaves UI/win.json out (.gitignore), so Undo could not bring it back");
    try expectEqualStrings("only here\n", try fixture.read("UI/win.json"));
    try expectEqualStrings(screen, try fixture.read("ui/win.json"));
    const removed = try fixture.remove("ui/win.json");
    try expectEqualStrings("", removed.refused);
    try expectEqualStrings("ui/win.json", removed.path);
    try expectEqualStrings("only here\n", try fixture.read("UI/win.json"));
}

test "a name nobody can read in a script is one the tool's own text warns of" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    const text = for (&api.tools) |*tool| {
        if (std.mem.eql(u8, tool.name, "remove_file")) break tool.description;
    } else return error.TestUnexpectedResult;
    try expect(std.mem.indexOf(u8, text, "first search the scripts for the file's own name") != null);
    try fixture.write("data/enemies.json", "{\"orc\": {\"brain\": \"brains/orc\"}}");
    for ([_]struct { words: []const u8, path: []const u8, script: []const u8 }{
        .{ .words = "gsub makes of another line's text", .path = "assets/sounds/dash.wav", .script = "local path = 'assets/sounds/NAME.wav'\nzigame.audio.play((path:gsub('NAME', name)))\n" },
        .{ .words = "a module whose name comes from another file", .path = "scripts/brains/orc.lua", .script = "local brain = zigame.require(self.brain)\n" },
    }) |unseen| {
        try fixture.write(unseen.path, "return {}\n");
        try fixture.write("scripts/player.lua", unseen.script);
        const removed = try fixture.remove(unseen.path);
        if (removed.refused.len == 0 and std.mem.indexOf(u8, text, unseen.words) != null) continue;
        std.debug.print("\"{s}\" is{s} in the tool's text, and with\n{s}the answer is \"{s}\"\n", .{
            unseen.words, if (std.mem.indexOf(u8, text, unseen.words) == null) " not" else "", unseen.script, removed.refused,
        });
        return error.TestUnexpectedResult;
    }
}

test "a file that a script may name stays, and the answer says what to do about it" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    const dash = "assets/effects/sounds/dash.wav";
    // One Git leaves out is a script of the game all the same.
    try fixture.write(".gitignore", ".zigame/\n/scripts/own.lua\n");
    try fixture.write(dash, "RIFF");
    for ([_]struct { path: []const u8 = "scripts/player.lua", script: []const u8, words: []const u8 }{
        .{ .script = "local folder = 'assets/effects'\nzigame.audio.play(folder .. '/sounds/' .. name .. '.wav')\n", .words = "may be used by scripts/player.lua:1, 2 (a name put together there fits it). Change that first, or the person can delete it by hand." },
        .{ .script = "zigame.audio.play(table.concat({ 'assets', 'effects', 'sounds', name }, '/') .. '.wav')\n", .words = "may be used by scripts/player.lua:1 (a name put together there fits it). Change that first, or the person can delete it by hand." },
        .{ .script = "zigame.audio.play((('assets/effects/sounds/NAME.wav'):gsub('NAME', name)))\n", .words = "may be used by scripts/player.lua:1 (a name put together there fits it). Change that first, or the person can delete it by hand." },
        .{ .path = "scripts/own.lua", .script = "zigame.audio.play('assets/effects/sounds/dash.wav')\n", .words = "is used by scripts/own.lua:1. Change that first." },
        .{ .path = "design/sounds.md", .script = "The dash is effects/sounds/dash.wav.\n", .words = "may be used by design/sounds.md:1 (has its name). Change that first, or the person can delete it by hand." },
    }) |case| {
        try fixture.write(case.path, case.script);
        try fixture.expectStays(dash, try std.fmt.allocPrint(fixture.arena.allocator(), "{s} {s}", .{ dash, case.words }));
        try fixture.write(case.path, "return {}\n");
    }
    try expectEqualStrings("", (try fixture.remove(dash)).refused);
}

test "while the game plays nothing is removed" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    try fixture.write("notes.txt", "old");
    try fixture.session.ops().setPlayState(.playing);
    try fixture.expectStays("notes.txt", "stop the game first");
    try fixture.session.ops().setPlayState(.stopped);
    try expectEqualStrings("", (try fixture.remove("notes.txt")).refused);
}

test "a file with many users names the first ones and says how many more" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    try fixture.write("assets/fox.png", "png");
    for (0..9) |index| {
        const path = try std.fmt.allocPrint(fixture.arena.allocator(), "scripts/s{d}.lua", .{index});
        try fixture.write(path, "\nlocal fox = \"assets/fox.png\"\n");
    }
    const answer = try fixture.remove("assets/fox.png");
    try expectEqual(@as(usize, 9), answer.users.len);
    try expectEqualStrings("assets/fox.png is used by scripts/s0.lua:2, scripts/s1.lua:2, scripts/s2.lua:2, scripts/s3.lua:2, scripts/s4.lua:2, scripts/s5.lua:2 and 3 more. Change those first.", answer.refused);
}

test "names are kept in any case, and only as whole names" {
    for ([_][]const u8{ "Project.json", "strings.json", "strings.de.json", "Strings.pt-BR.json", "subtitles.json", "src/root.zig", "Scenes/a.json", "worlds/moon.edits.json", "LICENSE", "assets/kit/License.txt", ".mcp.json", "assets/.hidden/x.png", "packages/coins/scripts/coin.lua", "saves/quick.json" }) |path| {
        if (remove_file_ops.neverRemoved(path) == null) {
            std.debug.print("{s} may be removed\n", .{path});
            return error.MayBeRemoved;
        }
    }
    for ([_][]const u8{ "ui/project.json", "ui/win.json", "ui/strings.de.json", "strings.notes.json", "src/enemy.zig", "scripts/scenes.lua", "assets/models/fox.glb", "art/fox.blend", "prefabs/enemy.json", "snapshots/late.json", "notes.md" }) |path| {
        try std.testing.expectEqual(@as(?[]const u8, null), remove_file_ops.neverRemoved(path));
    }
}
