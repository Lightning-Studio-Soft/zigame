//! The accounts' two files: what they keep, what they never lose, and which account a
//! project runs with. Everything in a scratch folder.
const std = @import("std");
const builtin = @import("builtin");
const account_mod = @import("account.zig");
const accounts = @import("accounts.zig");
const api = @import("api.zig");

const Account = account_mod.Account;
const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const is_windows = builtin.os.tag == .windows;

const old_project = if (is_windows) "C:\\games\\old" else "/games/old";
const new_project = if (is_windows) "C:\\games\\new" else "/games/new";

/// A folder for the two files.
const Scratch = struct {
    tmp: testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,

    fn start(self: *Scratch) !void {
        self.* = .{ .tmp = testing.tmpDir(.{}) };
        self.len = try self.tmp.dir.realPath(io, &self.buffer);
    }

    fn stop(self: *Scratch) void {
        self.tmp.cleanup();
    }

    fn place(self: *const Scratch) accounts.Place {
        return .{ .folder = self.buffer[0..self.len], .home = self.buffer[0..self.len] };
    }

    /// Keeps `account` and gives its id, which is freed with the test.
    fn save(self: *const Scratch, buffer: *[32]u8, account: Account) ![]const u8 {
        switch (try accounts.save(allocator, io, self.place(), account)) {
            .done => |id| {
                defer allocator.free(id);
                @memcpy(buffer[0..id.len], id);
                return buffer[0..id.len];
            },
            .problem => |problem| {
                std.debug.print("not kept: {t}\n", .{problem});
                return error.NotKept;
            },
        }
    }

    fn book(self: *const Scratch) !accounts.Book {
        return accounts.read(allocator, io, self.place());
    }

    fn write(self: *Scratch, name: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = name, .data = data });
    }

    /// The file's text, the caller's to free.
    fn text(self: *Scratch, name: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(io, name, allocator, .limited(1024 * 1024));
    }
};

test "a test build finds none of the person's own files" {
    var place: accounts.Place = .ofThisComputer(allocator);
    defer place.deinit(allocator);
    try expect(place.folder == null);
    var book = try accounts.read(allocator, io, place);
    defer book.deinit();
    try expectEqual(@as(usize, 0), book.entries.len);
    try testing.expectError(error.NoPlace, accounts.save(allocator, io, place, .{ .agent = .claude, .name = "Work" }));
}

test "an account is kept with everything in it, and its secret in a file of its own" {
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.stop();
    var id_buffer: [32]u8 = undefined;
    const id = try scratch.save(&id_buffer, .{
        .agent = .claude,
        .name = " Work ",
        .folder = "~/.claude-work",
        .arguments = &.{ "--add-dir", "shared art" },
        .variables = &.{ .{ .name = "ANTHROPIC_BASE_URL", .value = "https://gateway.example.com" }, .{ .name = "ANTHROPIC_AUTH_TOKEN", .value = "marker-of-a-secret", .secret = true } },
        .models = &.{"opus"},
    });
    try expectEqualStrings("claude-2", id);
    var book = try scratch.book();
    defer book.deinit();
    const entry = book.find(id).?;
    try expect(!entry.broken);
    try expectEqual(api.Provider.claude, entry.account.agent);
    try expectEqualStrings("Work", entry.account.name);
    try expectEqualStrings("~/.claude-work", entry.account.folder);
    try expectEqualStrings("shared art", entry.account.arguments[1]);
    try expectEqualStrings("https://gateway.example.com", entry.account.variables[0].value);
    try expectEqualStrings("opus", entry.account.models[0]);
    // A secret is named there, and nothing more.
    try expect(entry.account.variables[1].secret and entry.account.variables[1].value.len == 0);
    const text = try scratch.text(accounts.file_name);
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "marker-of-a-secret") == null);
    if (!is_windows) {
        const stat = try scratch.tmp.dir.statFile(io, accounts.secrets_name, .{});
        try expectEqual(@as(u32, 0o600), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
    }
    // Ready to start with, its secret with it and its folder whole.
    const ready = try accounts.ready(allocator, io, scratch.place(), entry);
    const set_up = ready.set_up;
    defer set_up.release();
    try expectEqualStrings("marker-of-a-secret", set_up.account.variables[1].value);
    try expect(std.fs.path.isAbsolute(set_up.account.folder));
}

test "the secrets' file is the person's alone even where one with wider rights lay before" {
    if (is_windows) return error.SkipZigTest;
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.stop();
    try scratch.write(accounts.secrets_name, "{ \"zigame_agent_secrets\": 1, \"values\": {} }");
    try scratch.tmp.dir.setFilePermissions(io, accounts.secrets_name, .fromMode(0o644), .{});
    var id_buffer: [32]u8 = undefined;
    _ = try scratch.save(&id_buffer, .{ .agent = .codex, .name = "Key", .variables = &.{.{ .name = "CODEX_API_KEY", .value = "marker-of-a-secret", .secret = true }} });
    // The other file too: a key may stand among the variables that are no secret.
    for ([_][]const u8{ accounts.secrets_name, accounts.file_name }) |name| {
        const stat = try scratch.tmp.dir.statFile(io, name, .{});
        try expectEqual(@as(u32, 0o600), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
    }
}

test "a secret that is left as it is keeps its value; one that is not on this computer stops the start at its field" {
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.stop();
    var id_buffer: [32]u8 = undefined;
    const id = try scratch.save(&id_buffer, .{ .agent = .claude, .name = "Work", .variables = &.{.{ .name = "ANTHROPIC_AUTH_TOKEN", .value = "marker-of-a-secret", .secret = true }} });
    // The form never shows the value: it comes back empty, which means "as it is".
    _ = try scratch.save(&id_buffer, .{ .id = id, .agent = .claude, .name = "Office", .variables = &.{.{ .name = "ANTHROPIC_AUTH_TOKEN", .secret = true }} });
    {
        var book = try scratch.book();
        defer book.deinit();
        try expectEqualStrings("Office", book.find(id).?.account.name);
        const ready = try accounts.ready(allocator, io, scratch.place(), book.find(id).?);
        defer ready.set_up.release();
        try expectEqualStrings("marker-of-a-secret", ready.set_up.account.variables[0].value);
    }
    // A new one without a value is not kept at all.
    const saved = try accounts.save(allocator, io, scratch.place(), .{ .agent = .claude, .name = "Other", .variables = &.{.{ .name = "ANTHROPIC_API_KEY", .secret = true }} });
    try expectEqual(.variable_no_value, std.meta.activeTag(saved.problem));

    // The value is not here, in each way it can be missing: it never starts empty.
    for ([_]?[]const u8{
        null,
        "{\"zigame_agent_secrets\":1,\"values\":{}}",
        "{\"zigame_agent_secrets\":1,\"values\":{\"claude-2\":{\"ANOTHER\":\"marker\"}}}",
        "{\"zigame_agent_secrets\":1,\"values\":{\"claude-2\":{\"ANTHROPIC_AUTH_TOKEN\":\"\"}}}",
    }) |text| {
        errdefer std.debug.print("the secrets' file: {s}\n", .{text orelse "not there"});
        if (text) |bytes| try scratch.write(accounts.secrets_name, bytes) else try scratch.tmp.dir.deleteFile(io, accounts.secrets_name);
        var book = try scratch.book();
        defer book.deinit();
        try expectEqualStrings("claude-2", id);
        switch (try accounts.ready(allocator, io, scratch.place(), book.find(id).?)) {
            .set_up => |set_up| {
                set_up.release();
                return error.StartsWithoutItsSecret;
            },
            .problem => |problem| {
                try expectEqual(.variable_no_value, std.meta.activeTag(problem));
                try expectEqual(account_mod.Field.variables, problem.field());
                try expectEqualStrings("ANTHROPIC_AUTH_TOKEN", problem.variable_no_value);
            },
        }
    }
}

/// The name of an account that is gone; an error when the choice is anything else.
fn goneName(choice: accounts.Choice) ![]const u8 {
    return switch (choice) {
        .gone => |gone| gone.name,
        else => error.AnotherTookItsPlace,
    };
}

/// The disk on which `agents.json` can't be replaced, as while another program holds it.
const Held = struct {
    vtable: std.Io.VTable,

    fn on(self: *Held) std.Io {
        self.vtable = io.vtable.*;
        self.vtable.dirRename = rename;
        return .{ .userdata = io.userdata, .vtable = &self.vtable };
    }

    fn rename(context: ?*anyopaque, old_dir: std.Io.Dir, old: []const u8, new_dir: std.Io.Dir, new: []const u8) std.Io.Dir.RenameError!void {
        if (std.mem.endsWith(u8, new, accounts.file_name)) return error.NoSpaceLeft;
        return io.vtable.dirRename(context, old_dir, old, new_dir, new);
    }
};

test "an account that could not be removed has lost its secret all the same, and can be removed again" {
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.stop();
    var id_buffer: [32]u8 = undefined;
    const id = try scratch.save(&id_buffer, .{ .agent = .claude, .name = "Work", .variables = &.{.{ .name = "ANTHROPIC_AUTH_TOKEN", .value = "marker-of-a-secret", .secret = true }} });
    var held: Held = undefined;
    try testing.expectError(error.WriteFailed, accounts.remove(allocator, held.on(), scratch.place(), id));
    // Whoever sees "could not be saved" still sees the account, and no key is left without one.
    const secrets = try scratch.text(accounts.secrets_name);
    defer allocator.free(secrets);
    try expect(std.mem.indexOf(u8, secrets, "marker-of-a-secret") == null);
    {
        var book = try scratch.book();
        defer book.deinit();
        try expect(book.find(id) != null);
    }
    try accounts.remove(allocator, io, scratch.place(), id);
    var book = try scratch.book();
    defer book.deinit();
    try expect(book.find(id) == null);
}

test "what a zigame that was ended while it wrote left of the secrets is gone after the next change" {
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.stop();
    const staged = accounts.secrets_name ++ accounts.staged_suffix;
    try scratch.write(staged, "{ \"values\": { \"claude-2\": { \"KEY\": \"marker-of-a-secret");
    var id_buffer: [32]u8 = undefined;
    _ = try scratch.save(&id_buffer, .{ .agent = .claude, .name = "Work", .folder = "~/.claude-work" });
    try testing.expectError(error.FileNotFound, scratch.tmp.dir.statFile(io, staged, .{}));
    // And nothing of its own stays, whether the swap works or not.
    var held: Held = undefined;
    try testing.expectError(error.WriteFailed, accounts.choose(allocator, held.on(), scratch.place(), old_project, .claude, "claude-2"));
    try testing.expectError(error.FileNotFound, scratch.tmp.dir.statFile(io, accounts.file_name ++ accounts.staged_suffix, .{}));
}

test "accounts with one folder have one sign-in, however the folder is written" {
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.stop();
    var buffers: [5][32]u8 = undefined;
    const key = try scratch.save(&buffers[0], .{ .agent = .claude, .name = "Key", .variables = &.{.{ .name = "ANTHROPIC_API_KEY", .value = "marker-of-a-secret", .secret = true }} });
    const work = try scratch.save(&buffers[1], .{ .agent = .claude, .name = "Work", .folder = "~/.claude-work" });
    const second = try scratch.save(&buffers[2], .{ .agent = .claude, .name = "Work too", .folder = "~/.claude-work/" });
    const spelled = try scratch.save(&buffers[3], .{ .agent = .claude, .name = "Spelled out", .folder = "~/.claude" });
    // Codex has folders of its own.
    const codex = try scratch.save(&buffers[4], .{ .agent = .codex, .name = "Work", .folder = "~/.codex-work" });
    var book = try scratch.book();
    defer book.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const home = scratch.place().home;
    try expectEqualStrings("claude", try book.sharesWith(arena, .claude, key, home, null) orelse "nobody");
    try expectEqualStrings("claude", try book.sharesWith(arena, .claude, spelled, home, null) orelse "nobody");
    try expectEqualStrings(work, try book.sharesWith(arena, .claude, second, home, null) orelse "nobody");
    try expect(try book.sharesWith(arena, .claude, work, home, null) == null);
    try expect(try book.sharesWith(arena, .codex, codex, home, null) == null);
    try expect(try book.sharesWith(arena, .claude, "claude", home, null) == null);
    // Where this computer's own variable names a folder, that one is the usual one's.
    const moved = try std.fs.path.join(arena, &.{ home.?, ".claude-work" });
    try expectEqualStrings("claude", try book.sharesWith(arena, .claude, work, home, moved) orelse "nobody");
    try expectEqualStrings("claude", try book.sharesWith(arena, .claude, key, home, moved) orelse "nobody");
    try expect(try book.sharesWith(arena, .claude, spelled, home, moved) == null);
}

test "an id is used once: an account added after one was removed takes over neither its conversations nor its secrets" {
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.stop();
    var first_buffer: [32]u8 = undefined;
    var second_buffer: [32]u8 = undefined;
    const first = try scratch.save(&first_buffer, .{ .agent = .claude, .name = "Work", .variables = &.{.{ .name = "ANTHROPIC_AUTH_TOKEN", .value = "marker-of-a-secret", .secret = true }} });
    try accounts.choose(allocator, io, scratch.place(), old_project, .claude, first);
    try accounts.remove(allocator, io, scratch.place(), first);
    {
        const secrets = try scratch.text(accounts.secrets_name);
        defer allocator.free(secrets);
        try expect(std.mem.indexOf(u8, secrets, "marker-of-a-secret") == null);
    }
    const second = try scratch.save(&second_buffer, .{ .agent = .claude, .name = "Work" });
    try expect(!std.mem.eql(u8, first, second));
    var book = try scratch.book();
    defer book.deinit();
    // The project was the first one's: it is told so, and the second does not step in.
    try expectEqualStrings("Work", try goneName(book.choiceFor(old_project, .claude, .{ .of = first })));
    const refused = try accounts.save(allocator, io, scratch.place(), .{ .id = second, .agent = .claude, .name = "Work", .variables = &.{.{ .name = "ANTHROPIC_AUTH_TOKEN", .secret = true }} });
    try expectEqual(.variable_no_value, std.meta.activeTag(refused.problem));

    // The count is lost (a person wrote in the file): what is still there says it as well.
    try scratch.write(accounts.file_name, "{\"zigame_agents\":1,\"accounts\":[],\"projects\":{\"/x\":{\"claude\":\"claude-7\"}},\"removed\":[{\"id\":\"claude-9\",\"name\":\"Old\"}]}");
    var third_buffer: [32]u8 = undefined;
    try expectEqualStrings("claude-10", try scratch.save(&third_buffer, .{ .agent = .claude, .name = "New" }));
}

test "a project from before accounts goes on with its old conversation, whatever was chosen elsewhere since" {
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.stop();
    // What such a project's files say (`state_file.conversationIn`, tested beside it).
    const conversation: accounts.Conversation = .usual;
    var id_buffer: [32]u8 = undefined;
    const work = try scratch.save(&id_buffer, .{ .agent = .claude, .name = "Work" });
    try accounts.choose(allocator, io, scratch.place(), new_project, .claude, work);
    var book = try scratch.book();
    defer book.deinit();
    try expectEqual(accounts.Choice.usual, book.choiceFor(old_project, .claude, conversation));
    // A project with no conversation yet begins with the one used last; Codex has none.
    try expectEqualStrings(work, book.choiceFor(old_project, .claude, .none).account.account.id);
    try expectEqual(accounts.Choice.usual, book.choiceFor(old_project, .codex, .none));
    try expectEqualStrings(work, book.choiceFor(new_project, .claude, .usual).account.account.id);
}

test "a chosen account that is gone is told by its name, and no other takes its place" {
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.stop();
    var id_buffer: [32]u8 = undefined;
    const work = try scratch.save(&id_buffer, .{ .agent = .codex, .name = "Work" });
    try accounts.choose(allocator, io, scratch.place(), old_project, .codex, work);
    try accounts.remove(allocator, io, scratch.place(), work);
    var book = try scratch.book();
    defer book.deinit();
    try expectEqualStrings("Work", try goneName(book.choiceFor(old_project, .codex, .none)));
    try expectEqualStrings("Work", try goneName(book.choiceFor(old_project, .codex, .usual)));
    // A new project does not begin with it either: it never was that project's.
    try expectEqual(accounts.Choice.usual, book.choiceFor(new_project, .codex, .none));
}

test "a file in a project can't choose an account: the person is asked" {
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.stop();
    var id_buffer: [32]u8 = undefined;
    const work = try scratch.save(&id_buffer, .{ .agent = .claude, .name = "Work" });
    var book = try scratch.book();
    defer book.deinit();
    try expectEqualStrings("Work", book.choiceFor(new_project, .claude, .{ .of = work }).unsure.account.name);
    // Its conversation was begun here, and zigame wrote that down itself.
    try accounts.remember(allocator, io, scratch.place(), new_project, .claude, work);
    var after = try scratch.book();
    defer after.deinit();
    try expectEqualStrings(work, after.choiceFor(new_project, .claude, .{ .of = work }).account.account.id);
    // What the person chose is not written over by that.
    try accounts.choose(allocator, io, scratch.place(), new_project, .claude, "claude");
    try accounts.remember(allocator, io, scratch.place(), new_project, .claude, work);
    var last = try scratch.book();
    defer last.deinit();
    try expectEqual(accounts.Choice.usual, last.choiceFor(new_project, .claude, .{ .of = work }));
}

test "a project is found however its path is written on this system" {
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.stop();
    var id_buffer: [32]u8 = undefined;
    const work = try scratch.save(&id_buffer, .{ .agent = .claude, .name = "Work" });
    try accounts.choose(allocator, io, scratch.place(), old_project, .claude, work);
    const again = if (is_windows) "c:/GAMES/old/" else old_project ++ "/";
    try accounts.choose(allocator, io, scratch.place(), again, .claude, "claude");
    var book = try scratch.book();
    defer book.deinit();
    try expectEqualStrings("claude", book.chosenIn(old_project, .claude).?);
    try expectEqual(@as(usize, 1), book.root.get("projects").?.object.count());
}

test "what a later zigame wrote beside is kept: its keys, its agents, its variables' own" {
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.stop();
    try scratch.write(accounts.file_name,
        \\{"zigame_agents":1,"later":{"a":[1,2.5]},"accounts":[
        \\ {"id":"someone-2","agent":"someone","name":"Another agent","theirs":true},
        \\ {"id":"claude-2","agent":"claude","name":"Work","colour":"blue","variables":[{"name":"ONE","value":"1","note":"kept"}]}],
        \\ "projects":{"/not/there/any/more":{"claude":"claude-2","someone":"someone-2"}}}
    );
    try scratch.write(accounts.secrets_name, "{\"zigame_agent_secrets\":1,\"values\":{\"someone-2\":{\"KEY\":\"of-someone\"}},\"later\":1}");
    {
        var book = try scratch.book();
        defer book.deinit();
        // Unseen here, for nobody knows how to start it.
        try expectEqual(@as(usize, 1), book.entries.len);
    }
    var id_buffer: [32]u8 = undefined;
    _ = try scratch.save(&id_buffer, .{ .id = "claude-2", .agent = .claude, .name = "Office", .variables = &.{ .{ .name = "ONE", .value = "2" }, .{ .name = "KEY", .value = "marker-of-a-secret", .secret = true } } });
    const text = try scratch.text(accounts.file_name);
    defer allocator.free(text);
    for ([_][]const u8{ "\"later\"", "2.5", "\"someone-2\"", "\"theirs\"", "\"blue\"", "\"kept\"", "/not/there/any/more", "\"Office\"" }) |needle| {
        if (std.mem.indexOf(u8, text, needle) != null) continue;
        std.debug.print("{s} is lost from:\n{s}\n", .{ needle, text });
        return error.Lost;
    }
    const secrets = try scratch.text(accounts.secrets_name);
    defer allocator.free(secrets);
    for ([_][]const u8{ "of-someone", "\"later\"", "marker-of-a-secret" }) |needle| try expect(std.mem.indexOf(u8, secrets, needle) != null);
}

test "a file of a later format, and one that is damaged, is never written over, and says why" {
    const Case = struct { text: []const u8, condition: accounts.Condition };
    for ([_]Case{
        .{ .text = "{\"zigame_agents\":2,\"accounts\":{\"all\":\"different\"}}", .condition = .newer },
        .{ .text = "{\"zigame_agents\":1,\"accounts\":[", .condition = .unreadable },
        .{ .text = "{\"something\":\"else\"}", .condition = .unreadable },
    }) |case| {
        var scratch: Scratch = undefined;
        try scratch.start();
        defer scratch.stop();
        try scratch.write(accounts.file_name, case.text);
        try testing.expectError(error.FileNotOurs, accounts.save(allocator, io, scratch.place(), .{ .agent = .claude, .name = "Work" }));
        try testing.expectError(error.FileNotOurs, accounts.choose(allocator, io, scratch.place(), new_project, .claude, "claude"));
        try testing.expectError(error.FileNotOurs, accounts.remove(allocator, io, scratch.place(), "claude-2"));
        const after = try scratch.text(accounts.file_name);
        defer allocator.free(after);
        try expectEqualStrings(case.text, after);
        var book = try scratch.book();
        defer book.deinit();
        try expectEqual(case.condition, book.condition);
        // Nobody can say what was chosen: nothing starts by itself with another account.
        try expect(book.choiceFor(new_project, .claude, .none) == .gone);
        try expect(case.condition.sentence().len > 0);
    }
}

test "two windows that write at the same moment lose nothing of each other" {
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.stop();
    const each = 6;
    const Writer = struct {
        place: accounts.Place,
        letter: u8,
        failure: ?anyerror = null,

        fn main(self: *@This()) void {
            self.write() catch |err| {
                self.failure = err;
            };
        }

        fn write(self: *@This()) !void {
            // A window is a process: it shares neither the allocator nor the `Io`.
            var threaded: std.Io.Threaded = .init_single_threaded;
            defer threaded.deinit();
            for (0..each) |index| {
                var name: [8]u8 = undefined;
                const saved = try accounts.save(std.heap.page_allocator, threaded.io(), self.place, .{
                    .agent = .claude,
                    .name = try std.fmt.bufPrint(&name, "{c}{d}", .{ self.letter, index }),
                    .variables = &.{.{ .name = "KEY", .value = "made-up-value", .secret = true }},
                });
                if (saved == .problem) return error.NotKept;
                std.heap.page_allocator.free(saved.done);
            }
        }
    };
    var writers: [3]Writer = .{ .{ .place = scratch.place(), .letter = 'a' }, .{ .place = scratch.place(), .letter = 'b' }, .{ .place = scratch.place(), .letter = 'c' } };
    var threads: [3]std.Thread = undefined;
    for (&writers, &threads) |*one, *thread| thread.* = try std.Thread.spawn(.{}, Writer.main, .{one});
    for (threads) |thread| thread.join();
    for (writers) |one| if (one.failure) |failure| return failure;
    var book = try scratch.book();
    defer book.deinit();
    try expectEqual(@as(usize, 3 * each), book.entries.len);
    for (book.entries, 0..) |entry, index| {
        for (book.entries[0..index]) |before| try expect(!std.mem.eql(u8, before.account.id, entry.account.id));
        const ready = try accounts.ready(allocator, io, scratch.place(), entry);
        ready.set_up.release();
    }
}

test "an entry that is not what it should be starts nothing, and says so" {
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.stop();
    try scratch.write(accounts.file_name,
        \\{"zigame_agents":1,"accounts":[
        \\ {"id":"claude-2","agent":"claude","name":"Work","folder":7},
        \\ {"id":"../claude-3","agent":"claude","name":"Outside"},
        \\ {"id":"codex-4","agent":"claude","name":"Another's id"},
        \\ {"id":"claude-5","agent":"claude","name":"Fine","variables":[{"name":"KEY","secret":true,"value":"written-by-hand"}]}]}
    );
    var book = try scratch.book();
    defer book.deinit();
    try expectEqual(@as(usize, 2), book.entries.len);
    try expectEqual(.unreadable, std.meta.activeTag((try accounts.ready(allocator, io, scratch.place(), book.find("claude-2").?)).problem));
    // A secret has no value in this file, whoever wrote one there.
    try expectEqual(.variable_no_value, std.meta.activeTag((try accounts.ready(allocator, io, scratch.place(), book.find("claude-5").?)).problem));
}

test "two accounts of one agent have two names, and the agent as it is found can be changed and set back" {
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.stop();
    var id_buffer: [32]u8 = undefined;
    _ = try scratch.save(&id_buffer, .{ .agent = .claude, .name = "Work" });
    const again = try accounts.save(allocator, io, scratch.place(), .{ .agent = .claude, .name = "work" });
    try expectEqual(.name_taken, std.meta.activeTag(again.problem));
    try expectEqualStrings("codex-2", try scratch.save(&id_buffer, .{ .agent = .codex, .name = "Work" }));

    try expectEqualStrings("claude", try scratch.save(&id_buffer, .{ .id = "claude", .agent = .claude, .folder = "~/elsewhere" }));
    {
        var book = try scratch.book();
        defer book.deinit();
        try expectEqualStrings("~/elsewhere", book.usual(.claude).?.account.folder);
        try expectEqual(accounts.Choice.usual, book.choiceFor(new_project, .claude, .none));
        try expectEqual(@as(usize, 2), book.countOf(.claude));
    }
    _ = try scratch.save(&id_buffer, .{ .id = "claude", .agent = .claude });
    var book = try scratch.book();
    defer book.deinit();
    try expect(book.usual(.claude) == null);
}
