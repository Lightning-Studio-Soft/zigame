//! The package ops on a real Session against a local bare repository standing
//! in for a URL (never the network): add pins the commit and the content hash,
//! a hand edit is a `check` error, update re-pins, remove refuses while a scene
//! uses the package, and a scene running a package's behaviour plays the same
//! way twice (the state digest). Each test skips when git is missing.
const std = @import("std");
const test_project = @import("../project/test_project.zig");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const packages = @import("../packages/packages.zig");
const test_repo = @import("../packages/test_repo.zig");
const package_ops = @import("package_ops.zig");
const cut_off = @import("../history/cut_off.zig");
const cut_off_stage = @import("../history/cut_off_stage.zig");
const git_process = @import("../util/git_process.zig");
const shared_file = @import("../util/shared_file.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;
const io = std.testing.io;

/// A behaviour that walks its entity along +x, one metre a second, with a
/// field for the speed — the kind of thing a package exists to share.
const walker_script =
    \\zigame.fields { speed = { 1, min = 0, max = 10, desc = "metres per second" } }
    \\function on_update(self, dt)
    \\  local position = self:get("Transform").position
    \\  self:set("Transform", { position = { x = position.x + self.fields.speed * dt } })
    \\end
    \\
;
const kit_manifest = "{\"name\":\"walkers\",\"version\":\"1.0.0\",\"description\":\"Things that walk.\"}\n";

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init(template: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        try test_project.createWithGit(root, template, "game");
        const session = try Session.open(allocator, io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    fn readFile(self: *Fixture, rel: []const u8) ![]u8 {
        return self.session.project.readFile(allocator, rel, 1 << 20);
    }

    fn writeFile(self: *Fixture, rel: []const u8, data: []const u8) !void {
        try self.session.project.writeFile(rel, data);
    }

    fn exists(self: *Fixture, rel: []const u8) bool {
        return self.session.project.exists(rel);
    }

    /// The checkpoint subject at HEAD.
    fn headSubject(self: *Fixture) ![]u8 {
        const result = try std.process.run(allocator, io, .{ .argv = &.{ "git", "log", "-1", "--format=%s" }, .cwd = .{ .path = self.root } });
        defer allocator.free(result.stderr);
        const trimmed = std.mem.trim(u8, result.stdout, " \r\n");
        const copy = try allocator.dupe(u8, trimmed);
        allocator.free(result.stdout);
        return copy;
    }

    /// Errors `check` reports whose path is under `packages/` or project.json.
    fn packageErrors(self: *Fixture) !usize {
        const report = try self.ops().check(allocator);
        defer Session.freeCheckResult(allocator, report);
        var count: usize = 0;
        for (report.diagnostics) |diagnostic| {
            if (diagnostic.severity != .err) continue;
            const path = diagnostic.path orelse continue;
            if (std.mem.startsWith(u8, path, "packages/") or std.mem.eql(u8, path, "project.json")) count += 1;
        }
        return count;
    }
};

/// A repository holding the `walkers` package. Skips without git.
fn walkerRepo() !test_repo.Repo {
    var repo = try test_repo.Repo.init(allocator, io);
    errdefer repo.deinit();
    _ = try repo.commit(&.{
        .{ .path = "package.json", .contents = kit_manifest },
        .{ .path = "scripts/walker.lua", .contents = walker_script },
    }, &.{}, "main");
    return repo;
}

fn requireGit(fixture: *Fixture) !void {
    const result = std.process.run(allocator, io, .{ .argv = &.{ "git", "rev-parse", "HEAD" }, .cwd = .{ .path = fixture.root } }) catch return error.SkipZigTest;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (!result.term.success()) return error.SkipZigTest;
}

fn scratchIsEmpty(fixture: *Fixture) !bool {
    const path = try std.fs.path.join(allocator, &.{ fixture.root, ".zigame", "packages" });
    defer allocator.free(path);
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return true;
    defer dir.close(io);
    var iterator = dir.iterate();
    return (try iterator.next(io)) == null;
}

test "add fetches a package from a git URL at a pinned commit, records it in project.json, and is one checkpoint" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try requireGit(&fixture);
    var repo = try walkerRepo();
    defer repo.deinit();
    const head = try repo.commit(&.{.{ .path = "README.md", .contents = "walkers\n" }}, &.{}, "main");

    var failure: api.PackageFailure = .{};
    var change = fixture.ops().addPackage(allocator, .{ .url = repo.bare, .failure = &failure }) catch |err| {
        std.debug.print("add failed: {s}\n", .{failure.message()});
        return err;
    };
    defer change.deinit();
    try expectEqualStrings("walkers", change.name);
    try expectEqualStrings("1.0.0", change.version);
    try expectEqualStrings(&head, change.rev);
    try expect(packages.content_hash.isWellFormed(change.hash));
    try expectEqual(@as(u32, 3), change.files);
    try expectEqual(@as(usize, 1), change.scripts.len);
    try expectEqualStrings("packages/walkers/scripts/walker.lua", change.scripts[0]);
    try expectEqual(@as(usize, 40), change.commit.len);
    const subject = try fixture.headSubject();
    defer allocator.free(subject);
    try expectEqualStrings("edit: Add package walkers 1.0.0", subject);

    // The files, and nothing of git's.
    try expect(fixture.exists("packages/walkers/scripts/walker.lua"));
    try expect(!fixture.exists("packages/walkers/.git"));
    try expect(try scratchIsEmpty(&fixture));
    // project.json pins it: name, url, the commit, the hash.
    const manifest = try fixture.readFile("project.json");
    defer allocator.free(manifest);
    try expect(std.mem.indexOf(u8, manifest, "\"packages\"") != null);
    try expect(std.mem.indexOf(u8, manifest, &head) != null);
    try expect(std.mem.indexOf(u8, manifest, change.hash) != null);
    try expectEqual(@as(usize, 0), try fixture.packageErrors());

    var listed = try fixture.ops().listPackages(allocator);
    defer listed.deinit();
    try expectEqual(@as(usize, 1), listed.packages.len);
    try expectEqual(api.PackageState.ok, listed.packages[0].state);
    try expectEqualStrings("Things that walk.", listed.packages[0].description);
    try expectEqualStrings(change.hash, listed.packages[0].actual_hash);
}

test "a package pins a branch, a tag or a commit, and url#rev is the same as rev" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try requireGit(&fixture);
    var repo = try walkerRepo();
    defer repo.deinit();
    const first = try repo.commit(&.{.{ .path = "CHANGES.md", .contents = "one\n" }}, &.{}, "main");
    try repo.tag("v1");
    _ = try repo.commit(&.{.{ .path = "CHANGES.md", .contents = "two\n" }}, &.{}, "main");

    var reference_buffer: [std.Io.Dir.max_path_bytes + 8]u8 = undefined;
    const with_fragment = try std.fmt.bufPrint(&reference_buffer, "{s}#v1", .{repo.bare});
    var change = try fixture.ops().addPackage(allocator, .{ .url = with_fragment });
    defer change.deinit();
    try expectEqualStrings(&first, change.rev);
    // The URL is recorded without the fragment: the rev says where it is.
    try expectEqualStrings(repo.bare, change.url);
}

test "a changed package file is a check error; update puts it back and re-pins a newer commit" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try requireGit(&fixture);
    var repo = try walkerRepo();
    defer repo.deinit();
    var added = try fixture.ops().addPackage(allocator, .{ .url = repo.bare });
    defer added.deinit();

    // A hand edit: the hash no longer matches, and check names it.
    try fixture.writeFile("packages/walkers/scripts/walker.lua", "function on_update(self, dt) end\n");
    try expectEqual(@as(usize, 1), try fixture.packageErrors());
    const report = try fixture.ops().check(allocator);
    defer Session.freeCheckResult(allocator, report);
    var named = false;
    for (report.diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "does not match the hash project.json records") != null) named = true;
    }
    try expect(named);
    var listed = try fixture.ops().listPackages(allocator);
    defer listed.deinit();
    try expectEqual(api.PackageState.modified, listed.packages[0].state);

    // A newer commit upstream; update takes it and says it replaced an edit.
    const newer = try repo.commit(&.{.{ .path = "scripts/walker.lua", .contents = walker_script ++ "-- faster soon\n" }}, &.{}, "main");
    var updated = try fixture.ops().updatePackage(allocator, .{ .name = "walkers" });
    defer updated.deinit();
    try expectEqualStrings(&newer, updated.rev);
    try expectEqualStrings(added.rev, updated.previous_rev);
    try expect(updated.was_modified);
    try expect(!std.mem.eql(u8, added.hash, updated.hash));
    try expectEqual(@as(usize, 0), try fixture.packageErrors());
    const subject = try fixture.headSubject();
    defer allocator.free(subject);
    try expectEqualStrings("edit: Update package walkers 1.0.0", subject);

    // And back to the first commit, by id.
    var pinned = try fixture.ops().updatePackage(allocator, .{ .name = "walkers", .rev = added.rev });
    defer pinned.deinit();
    try expectEqualStrings(added.rev, pinned.rev);
    try expectEqualStrings(added.hash, pinned.hash);
    try expect(!pinned.was_modified);
}

test "a package's folder with somebody's .env in it is neither replaced nor deleted, unless a checkpoint has that file" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try requireGit(&fixture);
    var repo = try walkerRepo();
    defer repo.deinit();
    var added = try fixture.ops().addPackage(allocator, .{ .url = repo.bare });
    defer added.deinit();
    const file = "packages/walkers/server/.env.local";
    const key = "API_KEY=for this person alone\n";
    try fixture.writeFile(file, key);

    for ([_]bool{ true, false }) |update| {
        errdefer std.debug.print("update: {}\n", .{update});
        var failure: api.PackageFailure = .{};
        const done = if (update)
            fixture.ops().updatePackage(allocator, .{ .name = "walkers", .failure = &failure })
        else
            fixture.ops().removePackage(allocator, .{ .name = "walkers", .force = true, .failure = &failure });
        try std.testing.expectError(error.EnvInTheWay, done);
        try expect(std.mem.indexOf(u8, failure.message(), file) != null);
        const left = try fixture.readFile(file);
        defer allocator.free(left);
        try expectEqualStrings(key, left);
    }

    for ([_][]const []const u8{ &.{ "git", "add", "-f", file }, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "by hand" } }) |argv| {
        const result = try std.process.run(allocator, io, .{ .argv = argv, .cwd = .{ .path = fixture.root } });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        try expect(result.term.success());
    }
    var removed = try fixture.ops().removePackage(allocator, .{ .name = "walkers" });
    defer removed.deinit();
    try expect(removed.was_modified);
    try expect(!fixture.exists("packages"));
}

test "what somebody has of their own in a package's folder outlives an update and a removal, and is back after Undo" {
    for ([_]bool{ true, false }) |update| {
        errdefer std.debug.print("update: {}\n", .{update});
        var fixture = try Fixture.init("empty");
        defer fixture.deinit();
        try requireGit(&fixture);
        var repo = try walkerRepo();
        defer repo.deinit();
        var added = try fixture.ops().addPackage(allocator, .{ .url = repo.bare });
        defer added.deinit();
        const script = "packages/walkers/scripts/walker.lua";
        const notes = "packages/walkers/notes/today.txt";
        // An edit that a checkpoint has, one that none has, and a file that git leaves alone.
        try fixture.writeFile("packages/walkers/README.md", "read this\n");
        try fixture.writeFile(".gitignore", ".zigame/\nnotes/\n");
        Session.freeCheckpointResult(allocator, try fixture.ops().checkpoint(allocator, .{ .summary = "a readme" }));
        try fixture.writeFile(script, "-- mine\n");
        try fixture.writeFile(notes, "for this person alone\n");

        var change = if (update)
            try fixture.ops().updatePackage(allocator, .{ .name = "walkers" })
        else
            try fixture.ops().removePackage(allocator, .{ .name = "walkers" });
        defer change.deinit();
        try expect(change.was_modified);
        try expectEqualStrings(notes ++ " and " ++ script, change.kept);
        const words = try change.editsText(allocator);
        defer allocator.free(words);
        try expect(std.mem.startsWith(u8, words, "what no checkpoint has of them is kept aside as "));
        try expect(!fixture.exists(notes));
        try expectEqual(update, fixture.exists(script));
        const sets = try fixture.ops().listAside(allocator);
        defer sets.deinit();
        const set = sets.find(change.aside) orelse return error.NothingKept;
        try expectEqual(@as(usize, 2), set.files.len);

        // Undo has a file of its own where the script was: that one stays in the set.
        Session.freeUndoResult(allocator, try fixture.session.undoLastCheckpoint(allocator));
        const back = try fixture.readFile(notes);
        defer allocator.free(back);
        try expectEqualStrings("for this person alone\n", back);
        try expect(fixture.exists("packages/walkers/README.md"));
        const left = try fixture.ops().listAside(allocator);
        defer left.deinit();
        try expectEqualStrings(script, (left.find(change.aside) orelse return error.SetGone).files[0].path);
        (try fixture.ops().restoreAside(allocator, change.aside)).deinit();
        const mine = try fixture.readFile(script);
        defer allocator.free(mine);
        try expectEqualStrings("-- mine\n", mine);
    }
}

test "an edit of a package that a checkpoint has is in the history, and nothing is kept aside" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try requireGit(&fixture);
    var repo = try walkerRepo();
    defer repo.deinit();
    var added = try fixture.ops().addPackage(allocator, .{ .url = repo.bare });
    defer added.deinit();
    try fixture.writeFile("packages/walkers/scripts/walker.lua", "-- mine\n");
    Session.freeCheckpointResult(allocator, try fixture.ops().checkpoint(allocator, .{ .summary = "slower" }));
    var updated = try fixture.ops().updatePackage(allocator, .{ .name = "walkers" });
    defer updated.deinit();
    try expectEqualStrings("", updated.aside);
    try expectEqualStrings("those edits are in the history", try updated.editsText(allocator));
}

test "a shipped game does not re-hash its packages at launch; the workshop does" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try requireGit(&fixture);
    var added = try fixture.ops().addPackage(allocator, .{ .url = "zigame:pickups" });
    defer added.deinit();
    try fixture.writeFile("packages/pickups/scripts/pickup.lua", "-- edited\n");
    // The editor, the CLI, `zigame mcp`: one line for the edited package.
    try expectEqual(@as(usize, 1), package_ops.verifyOnOpen(fixture.session));
    // A packaged game (native or web) opens its bundle read-only: `build`
    // checked the packages already, and a wasm32 host cannot always walk a
    // folder (the digest check's module logged "could not be read whole").
    fixture.session.project.side_files = false;
    defer fixture.session.project.side_files = true;
    try expectEqual(@as(usize, 0), package_ops.verifyOnOpen(fixture.session));
}

test "remove refuses while a scene names the package, then deletes it and its entry" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try requireGit(&fixture);
    var repo = try walkerRepo();
    defer repo.deinit();
    var added = try fixture.ops().addPackage(allocator, .{ .url = repo.bare });
    defer added.deinit();
    const walker = try fixture.ops().spawn(.{ .name = "Walker", .components_json = "{\"Transform\":{},\"Script\":{\"path\":\"packages/walkers/scripts/walker.lua\"}}" });
    try fixture.ops().saveScene("scenes/main.json");

    var failure: api.PackageFailure = .{};
    try std.testing.expectError(error.PackageInUse, fixture.ops().removePackage(allocator, .{ .name = "walkers", .failure = &failure }));
    try expect(std.mem.indexOf(u8, failure.message(), "scenes/main.json") != null);
    try expect(fixture.exists("packages/walkers/package.json"));
    // A cue's effect or sound is a use as well.
    try fixture.ops().destroy(walker);
    try fixture.ops().saveScene("scenes/main.json");
    try fixture.session.project.writeFile("cues/dust.cue.json", "{ \"effect\": \"packages/walkers/prefabs/dust.json\" }");
    try std.testing.expectError(error.PackageInUse, fixture.ops().removePackage(allocator, .{ .name = "walkers", .failure = &failure }));
    try expect(std.mem.indexOf(u8, failure.message(), "cues/dust.cue.json") != null);

    var removed = try fixture.ops().removePackage(allocator, .{ .name = "walkers", .force = true });
    defer removed.deinit();
    try expectEqual(@as(usize, 1), removed.used_by.len);
    try expect(!fixture.exists("packages"));
    const manifest = try fixture.readFile("project.json");
    defer allocator.free(manifest);
    try expect(std.mem.indexOf(u8, manifest, "\"packages\"") == null);
    const subject = try fixture.headSubject();
    defer allocator.free(subject);
    try expectEqualStrings("edit: Remove package walkers", subject);
}

test "remove refuses while a film, a conversation or a quest names the package" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try requireGit(&fixture);
    var added = try fixture.ops().addPackage(allocator, .{ .url = "zigame:pickups" });
    defer added.deinit();
    for ([_][2][]const u8{
        .{ "timelines/gate.timeline.json", "{ \"length\": 2, \"actors\": [ { \"at\": 0, \"name\": \"Coin\", \"prefab\": \"packages/pickups/prefabs/coin.json\" } ] }" },
        .{ "talks/guard.talk.json", "{ \"lines\": [ { \"say\": \"Halt!\", \"voice\": \"packages/pickups/assets/halt.wav\" } ] }" },
        .{ "quests/coins.quest.json", "{ \"title\": \"Coins\", \"note\": \"what packages/pickups/ lays out\", \"steps\": [ { \"id\": \"one\" } ] }" },
    }) |user| {
        try fixture.writeFile(user[0], user[1]);
        var failure: api.PackageFailure = .{};
        try std.testing.expectError(error.PackageInUse, fixture.ops().removePackage(allocator, .{ .name = "pickups", .failure = &failure }));
        try expect(std.mem.indexOf(u8, failure.message(), user[0]) != null);
        try fixture.writeFile(user[0], "{}");
    }
}

test "add refuses, with the reason, what it may not do" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try requireGit(&fixture);
    var repo = try walkerRepo();
    defer repo.deinit();
    var failure: api.PackageFailure = .{};

    // A URL git would read as an option never reaches git.
    try std.testing.expectError(error.InvalidPackageReference, fixture.ops().addPackage(allocator, .{ .url = "--upload-pack=touch pwned", .failure = &failure }));
    // A revision the repository does not have.
    failure = .{};
    try std.testing.expectError(error.FetchFailed, fixture.ops().addPackage(allocator, .{ .url = repo.bare, .rev = "no-such-tag", .failure = &failure }));
    try expect(std.mem.indexOf(u8, failure.message(), "no-such-tag") != null);
    // A repository that is not a package.
    var bare_repo = try test_repo.Repo.init(allocator, io);
    defer bare_repo.deinit();
    _ = try bare_repo.commit(&.{.{ .path = "README.md", .contents = "not a package\n" }}, &.{}, "main");
    failure = .{};
    try std.testing.expectError(error.NotAPackage, fixture.ops().addPackage(allocator, .{ .url = bare_repo.bare, .failure = &failure }));
    try expect(std.mem.indexOf(u8, failure.message(), "package.json") != null);
    // A package this engine does not carry.
    try std.testing.expectError(error.InvalidPackageReference, fixture.ops().addPackage(allocator, .{ .url = "zigame:no-such-kit" }));
    // Twice.
    var added = try fixture.ops().addPackage(allocator, .{ .url = repo.bare });
    defer added.deinit();
    failure = .{};
    try std.testing.expectError(error.PackageExists, fixture.ops().addPackage(allocator, .{ .url = repo.bare, .failure = &failure }));
    try expect(std.mem.indexOf(u8, failure.message(), "update") != null);
    // While playing.
    try fixture.ops().setPlayState(.playing);
    try std.testing.expectError(error.PlayInProgress, fixture.ops().updatePackage(allocator, .{ .name = "walkers" }));
    try fixture.ops().setPlayState(.stopped);
    // Nothing was left behind by any of it.
    try expect(try scratchIsEmpty(&fixture));
}

test "a scene using a package behaviour runs it, and two runs agree on the state digest" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try requireGit(&fixture);
    var repo = try walkerRepo();
    defer repo.deinit();
    var added = try fixture.ops().addPackage(allocator, .{ .url = repo.bare });
    defer added.deinit();
    const walker = try fixture.ops().spawn(.{ .name = "Walker", .components_json = "{\"Transform\":{},\"Script\":{\"path\":\"packages/walkers/scripts/walker.lua\"}}" });
    // The package's field, set on this entity: its value lives in the scene.
    try fixture.ops().setComponent(.{ .entity = walker, .component = "Script", .fields_json = "{\"speed\":2}" });
    try fixture.ops().saveScene("scenes/main.json");
    const scene = try fixture.readFile("scenes/main.json");
    defer allocator.free(scene);
    try expect(std.mem.indexOf(u8, scene, "\"speed\": 2") != null);

    const digests = try playAndDigest(fixture.root, walker);
    const again = try playAndDigest(fixture.root, walker);
    try expectEqual(digests.after, again.after);
    try expect(digests.before != digests.after);
    // Two metres a second for one second: the package's field, from the scene.
    try expect(@abs(digests.x - 2.0) < 0.05);
}

const Played = struct { before: u64, after: u64, x: f32 };

/// Open the project fresh, play 60 frames, and read the digest and the
/// walker's x.
fn playAndDigest(root: []const u8, walker: api.Entity) !Played {
    const session = try Session.open(allocator, io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    const before = session.stateDigest();
    try session.ops().setPlayState(.playing);
    try session.ops().step(60);
    if (session.scriptErrors().len > 0) {
        std.debug.print("script error: {s}\n", .{session.scriptErrors()[0].message});
        return error.ScriptFailed;
    }
    const transform = session.world.getComponent(walker, @import("../components/mod.zig").Transform).?;
    return .{ .before = before, .after = session.stateDigest(), .x = transform.position[0] };
}

test "a package's prefab is listed, placed by its path, saved as an instance entry and expanded again on load, and never applied to" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try requireGit(&fixture);
    var repo = try test_repo.Repo.init(allocator, io);
    defer repo.deinit();
    _ = try repo.commit(&.{
        .{ .path = "package.json", .contents = "{\"name\":\"crates\",\"version\":\"0.1.0\",\"description\":\"A crate that spins.\"}\n" },
        .{ .path = "prefabs/crate.json", .contents =
        \\{"zigame_scene": 1, "entities": [
        \\  {"id": 1, "name": "Crate", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube"}, "Spinner": {"degrees_per_second": 45}}}
        \\]}
        },
    }, &.{}, "main");
    var added = try fixture.ops().addPackage(allocator, .{ .url = repo.bare });
    defer added.deinit();
    var listed = try fixture.ops().listPackages(allocator);
    defer listed.deinit();
    try expectEqualStrings("packages/crates/prefabs/crate.json", listed.packages[0].prefabs[0]);

    // `/prefabs` and `list_prefabs` offer it beside the project's own.
    const prefabs = try fixture.ops().listPrefabs(allocator);
    defer Session.freePrefabSummaries(allocator, prefabs);
    try expectEqual(@as(usize, 1), prefabs.len);
    try expectEqualStrings("packages/crates/prefabs/crate.json", prefabs[0].path);
    try expectEqualStrings("Crate", prefabs[0].name);

    const crate = try fixture.ops().instantiate(.{ .path = "packages/crates/prefabs/crate.json", .position = .{ 2, 0, 0 } });
    // Only a read may name a package's prefab: a new prefab goes to prefabs/.
    try std.testing.expectError(error.InvalidField, fixture.ops().makePrefab(allocator, .{ .entity = crate, .path = "packages/crates/prefabs/other.json" }));
    // Applying an override into the pinned file is refused; the file is untouched.
    fixture.session.world.getComponentMut(crate, @import("../components/mod.zig").Spinner).?.degrees_per_second = 90;
    try std.testing.expectError(error.NotSupported, fixture.ops().applyPrefab(allocator, .{ .entity = crate }));
    fixture.session.world.getComponentMut(crate, @import("../components/mod.zig").Spinner).?.degrees_per_second = 45;
    try fixture.ops().saveScene("scenes/main.json");
    const scene = try fixture.readFile("scenes/main.json");
    defer allocator.free(scene);
    // Nothing of the package was copied into the scene: one entry names it.
    try expect(std.mem.indexOf(u8, scene, "\"prefab\": \"packages/crates/prefabs/crate.json\"") != null);
    try expect(std.mem.indexOf(u8, scene, "\"degrees_per_second\"") == null);

    try fixture.ops().loadScene("scenes/main.json");
    const reloaded = fixture.session.findEntityByName("Crate") orelse return error.InstanceNotExpanded;
    try expectEqual(crate, reloaded);
    try expect(fixture.session.world.getComponent(reloaded, @import("../components/mod.zig").Spinner) != null);
    try expectEqual(@as(usize, 0), try fixture.packageErrors());
}

test "a carried package adds offline, and update lays down this engine's copy" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try requireGit(&fixture);
    var added = try fixture.ops().addPackage(allocator, .{ .url = "zigame:coins" });
    defer added.deinit();
    try expectEqualStrings("coins", added.name);
    try expectEqualStrings("zigame:coins", added.url);
    try expectEqualStrings(packages.builtin.rev, added.rev);
    try expect(fixture.exists("packages/coins/scripts/coin.lua"));
    try expectEqual(@as(usize, 0), try fixture.packageErrors());

    try fixture.writeFile("packages/coins/scripts/coin.lua", "-- edited\n");
    var restored = try fixture.ops().updatePackage(allocator, .{ .name = "coins" });
    defer restored.deinit();
    try expect(restored.was_modified);
    try expectEqualStrings(added.hash, restored.hash);
    try expectEqual(@as(usize, 0), try fixture.packageErrors());
}

test "the package ops cross the owner-thread mailbox" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try requireGit(&fixture);
    const Worker = struct {
        done: std.atomic.Value(bool) = .init(false),
        failed: ?api.PackageError = null,
        names: usize = 0,
        fn run(self: *@This(), ops: api.Ops) void {
            defer self.done.store(true, .release);
            var change = ops.addPackage(allocator, .{ .url = "zigame:pickups" }) catch |err| {
                self.failed = err;
                return;
            };
            change.deinit();
            var listed = ops.listPackages(allocator) catch |err| {
                self.failed = err;
                return;
            };
            defer listed.deinit();
            self.names = listed.packages.len;
        }
    };
    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &worker, fixture.session.threadSafeOps() });
    while (!worker.done.load(.acquire)) {
        _ = fixture.session.pump();
        std.Thread.yield() catch {};
    }
    thread.join();
    try expect(worker.failed == null);
    try expectEqual(@as(usize, 1), worker.names);
}

test "a repository of somebody's own in a package's folder, and a link there, outlive an update and a removal" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // making a link needs a right
    for ([_]bool{ true, false }) |update| for ([_]bool{ true, false }) |edited| {
        errdefer std.debug.print("update: {}, edited: {}\n", .{ update, edited });
        var fixture = try Fixture.init("empty");
        defer fixture.deinit();
        try requireGit(&fixture);
        var repo = try walkerRepo();
        defer repo.deinit();
        var added = try fixture.ops().addPackage(allocator, .{ .url = repo.bare });
        defer added.deinit();
        // They work on the package where it is: these commits are nowhere else.
        try fixture.writeFile("packages/walkers/.git/HEAD", "ref: refs/heads/mine\n");
        try fixture.writeFile("packages/walkers/.git/refs/heads/mine", "of a commit that is only here\n");
        const link = try std.fs.path.join(allocator, &.{ fixture.root, "packages/walkers/art" });
        defer allocator.free(link);
        try std.Io.Dir.cwd().symLink(std.testing.io, "/somewhere/of/theirs", link, .{});
        if (edited) try fixture.writeFile("packages/walkers/scripts/walker.lua", "-- mine\n");
        var change = if (update)
            try fixture.ops().updatePackage(allocator, .{ .name = "walkers" })
        else
            try fixture.ops().removePackage(allocator, .{ .name = "walkers" });
        defer change.deinit();
        const sets = try fixture.ops().listAside(allocator);
        defer sets.deinit();
        try expect(change.was_modified);
        const set = sets.find(change.aside) orelse return error.NothingKept;
        var found: usize = 0;
        for (set.files) |file| for ([_][]const u8{ "packages/walkers/.git/HEAD", "packages/walkers/.git/refs/heads/mine", "packages/walkers/art" }) |name| {
            if (std.mem.eql(u8, file.path, name)) found += 1;
        };
        try expectEqual(@as(usize, 3), found);
        try expectEqual(@as(usize, if (edited) 4 else 3), set.files.len);
    };
}

test "a change in a package that git was told not to look at outlives an update and a removal" {
    for ([_]bool{ true, false }) |update| {
        errdefer std.debug.print("update: {}\n", .{update});
        var fixture = try Fixture.init("empty");
        defer fixture.deinit();
        try requireGit(&fixture);
        var repo = try walkerRepo();
        defer repo.deinit();
        var added = try fixture.ops().addPackage(allocator, .{ .url = repo.bare });
        defer added.deinit();
        const script = "packages/walkers/scripts/walker.lua";
        const marked = try std.process.run(allocator, io, .{ .argv = &.{ "git", "update-index", "--assume-unchanged", "--", script }, .cwd = .{ .path = fixture.root } });
        allocator.free(marked.stdout);
        allocator.free(marked.stderr);
        try fixture.writeFile(script, "-- mine\n");
        var change = if (update)
            try fixture.ops().updatePackage(allocator, .{ .name = "walkers" })
        else
            try fixture.ops().removePackage(allocator, .{ .name = "walkers" });
        defer change.deinit();
        try expectEqualStrings(script, change.kept);
        const kept = try std.fmt.allocPrint(allocator, ".zigame/aside/{s}/files/{s}", .{ change.aside, script });
        defer allocator.free(kept);
        const mine = try fixture.readFile(kept);
        defer allocator.free(mine);
        try expectEqualStrings("-- mine\n", mine);
    }
}

test "an update of a package that cannot be written gives back what somebody has in its folder" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // the rights of a folder
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try requireGit(&fixture);
    var repo = try walkerRepo();
    defer repo.deinit();
    var added = try fixture.ops().addPackage(allocator, .{ .url = repo.bare });
    defer added.deinit();
    try fixture.writeFile("packages/walkers/notes.txt", "for this person alone\n");
    const folder = try std.fs.path.join(allocator, &.{ fixture.root, "packages" });
    defer allocator.free(folder);
    var dir = try std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true });
    defer dir.close(io);
    try dir.setPermissions(io, .fromMode(0o500));
    const updated = fixture.ops().updatePackage(allocator, .{ .name = "walkers" });
    try dir.setPermissions(io, .fromMode(0o755));
    try std.testing.expectError(error.IoFailed, updated);
    const back = try fixture.readFile("packages/walkers/notes.txt");
    defer allocator.free(back);
    try expectEqualStrings("for this person alone\n", back);
    const sets = try fixture.ops().listAside(allocator);
    defer sets.deinit();
    try expectEqual(@as(usize, 0), sets.items.len);
}

test "a package whose files can't be moved aside stays, and no lock is left behind" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // the rights of a folder
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try requireGit(&fixture);
    var repo = try walkerRepo();
    defer repo.deinit();
    var added = try fixture.ops().addPackage(allocator, .{ .url = repo.bare });
    defer added.deinit();
    try fixture.writeFile("packages/walkers/notes/today.txt", "for this person alone\n");
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try std.Io.Dir.cwd().openDir(io, try std.fs.path.join(arena, &.{ fixture.root, "packages/walkers/notes" }), .{ .iterate = true });
    defer dir.close(io);
    try dir.setPermissions(io, .fromMode(0o500));
    const removed = fixture.ops().removePackage(allocator, .{ .name = "walkers" });
    try dir.setPermissions(io, .fromMode(0o755));
    try std.testing.expectError(error.IoFailed, removed);
    const back = try fixture.readFile("packages/walkers/notes/today.txt");
    defer allocator.free(back);
    try expectEqualStrings("for this person alone\n", back);

    // This zigame goes on, and another one can put files back meanwhile.
    const lock = try shared_file.create(.cwd(), io, try std.fs.path.join(arena, &.{ fixture.root, ".zigame/aside/.lock" }), .{});
    defer lock.close(io);
    try expect(try lock.tryLock(io, .exclusive));
}

test "an update and a removal of a package that are cut off give back what somebody has in its folder" {
    for ([_]bool{ true, false }) |update| {
        errdefer std.debug.print("update: {}\n", .{update});
        var fixture = try Fixture.init("empty");
        defer fixture.deinit();
        try requireGit(&fixture);
        var repo = try walkerRepo();
        defer repo.deinit();
        var added = try fixture.ops().addPackage(allocator, .{ .url = repo.bare });
        defer added.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const files = [_][]const u8{ "packages/walkers/scripts/walker.lua", "packages/walkers/notes/today.txt" };
        for (files) |name| try fixture.writeFile(name, "-- mine\n");

        const copy = try std.fs.path.join(arena, &.{ std.fs.path.dirname(fixture.root).?, "crashed" });
        var crash: cut_off_stage.Crash = .{ .arena = arena, .root = fixture.root, .copy = copy, .after = 1 };
        crash.begin();
        const did = if (update)
            fixture.ops().updatePackage(allocator, .{ .name = "walkers" })
        else
            fixture.ops().removePackage(allocator, .{ .name = "walkers" });
        try crash.end();
        var change = try did;
        change.deinit();

        for (files) |name| try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, try std.fs.path.join(arena, &.{ copy, name }), .{}));
        const mended = cut_off.mend(arena, io, copy) orelse return error.NothingMended;
        try expectEqual(files.len, mended.back.len);
        for (files) |name| try expectEqualStrings("-- mine\n", try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ copy, name }), arena, .limited(100)));
        try expectEqual(null, cut_off.mend(arena, io, copy));
        // The other one is done: the set is there, and nothing of it goes back.
        try expectEqual(null, cut_off.mend(arena, io, fixture.root));
    }
}

test "a repository of somebody's own that comes back with an Undo is one that git knows" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try requireGit(&fixture);
    var repo = try walkerRepo();
    defer repo.deinit();
    var added = try fixture.ops().addPackage(allocator, .{ .url = repo.bare });
    defer added.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const folder = try std.fs.path.join(arena, &.{ fixture.root, "packages/walkers" });
    const ask = struct {
        fn ask(at: std.mem.Allocator, root: []const u8, argv: []const []const u8) ![]const u8 {
            const result = try git_process.run(at, io, root, argv);
            errdefer std.debug.print("git {s}: {s}\n", .{ argv[1], result.stderr });
            if (!result.term.success()) return error.GitFailed;
            return result.stdout;
        }
    }.ask;
    _ = try ask(arena, folder, &.{ "git", "init", "-q" });
    _ = try ask(arena, folder, &.{ "git", "-c", "user.name=Tester", "-c", "user.email=tester@example.invalid", "commit", "-q", "--allow-empty", "-m", "only here" });
    const commit = try ask(arena, folder, &.{ "git", "rev-parse", "HEAD" });
    // All in one file now, and `refs/` has nothing but empty folders.
    _ = try ask(arena, folder, &.{ "git", "pack-refs", "--all" });

    var change = try fixture.ops().removePackage(allocator, .{ .name = "walkers" });
    defer change.deinit();
    try expect(!fixture.exists("packages/walkers/.git"));
    Session.freeUndoResult(allocator, try fixture.session.undoLastCheckpoint(allocator));
    try expectEqualStrings(commit, try ask(arena, folder, &.{ "git", "rev-parse", "HEAD" }));
}
