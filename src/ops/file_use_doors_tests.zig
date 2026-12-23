//! **What uses a file has one answer, whoever asks** (`assets/usage.zig`): the
//! list of `/assets` with its Delete unused, `zigame asset rm` and
//! `remove_file`. A file one of them kept and another took would be lost.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const git_process = @import("../util/git_process.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const io = std.testing.io;

/// An asset, and the file of the project that uses it.
const Case = struct { asset: []const u8, file: []const u8, text: []const u8 };

const scene = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 1, \"name\": \"L\", \"components\": {\"Sprite\": {\"texture\": \"";

const cases = [_]Case{
    .{ .asset = "assets/a/dash.wav", .file = "scripts/a.lua", .text = "zigame.audio.play(\"assets/a/\" .. name .. \".wav\")\n" },
    .{ .asset = "assets/b/dash.wav", .file = "scripts/b.lua", .text = "zigame.audio.play((\"assets/b/%s.wav\"):format(name))\n" },
    .{ .asset = "assets/c.png", .file = "packages/coins/scripts/c.lua", .text = "self:set(\"Sprite\", { texture = \"assets/c.png\" })\n" },
    .{ .asset = "assets/d.png", .file = "src/root.zig", .text = "const picture = \"assets/d.png\";\n" },
    .{ .asset = "assets/e.png", .file = "tests/play.lua", .text = "t.expect(zigame.world.find(\"A\"):get(\"Sprite\").texture == \"assets/e.png\")\n" },
    .{ .asset = "assets/f.png", .file = "assets/f.mtl", .text = "newmtl crate\nmap_Kd f.png\n" },
    .{ .asset = "assets/g.png", .file = "ui/menu/title.json", .text = scene ++ "assets/g.png\"}}}]}" },
    .{ .asset = "assets/h.png", .file = "data/skins.json", .text = "{\"red\": \"assets/h.png\"}" },
    .{ .asset = "assets/i.png", .file = "assets/skins/list.json", .text = "{\"red\": \"assets/i.png\"}" },
    .{ .asset = "assets/j.png", .file = "scripts/j.lua", .text = "local s = [[assets/j.png]]\n" },
    .{ .asset = "assets/k.png", .file = "tools/k.lua", .text = "local s = \"assets/k.png\"\n" },
    .{ .asset = "assets/l.png", .file = "snapshots/late.json", .text = scene ++ "assets/l.png\"}}}]}" },
    .{ .asset = "assets/models/fox.glb", .file = "art/fox.blend", .text = "BLENDER" },
    .{ .asset = "assets/m_dark.png", .file = "scripts/m.lua", .text = "local dark = path:gsub(\"%.png$\", \"_dark.png\")\n" },
    .{ .asset = "assets/n/dash.wav", .file = "lib/n.lua", .text = "return function(name) return \"assets/n/\" .. name .. \".wav\" end\n" },
    .{ .asset = "assets/fonts/title.ttf", .file = "ui/title.json", .text = "{\"font\": \"assets/fonts/title.ttf\"}" },
    // It says who made the font.
    .{ .asset = "assets/fonts/NOTICE.txt", .file = "assets/fonts/title.ttf", .text = "x" },
    // Worn in the scene as it is open, and saved nowhere.
    .{ .asset = "assets/worn.png", .file = "scenes/main.json", .text = "" },
};

/// The one that nothing uses.
pub const idle = "assets/idle.png";

/// A project with all of it, and its scene open.
pub const Game = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    session: *Session,

    pub fn init(history: bool) !Game {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const root = try std.fs.path.join(arena.allocator(), &.{ try tmp.dir.realPathFileAlloc(io, ".", arena.allocator()), "game" });
        var project = try Project.createWithOptions(allocator, root, "empty", "Game", .{ .git = history });
        project.deinit();
        if (history) {
            const ran = git_process.run(arena.allocator(), io, root, &.{ "git", "rev-parse", "HEAD" }) catch return error.SkipZigTest;
            if (!ran.term.success()) return error.SkipZigTest;
        }
        const session = try Session.open(allocator, io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        for (&cases) |*case| {
            if (case.text.len != 0) try session.project.writeFile(case.file, case.text);
            try session.project.writeFile(case.asset, "x");
        }
        try session.project.writeFile(idle, "x");
        _ = try session.ops().spawn(.{ .name = "Worn", .components_json = "{\"Sprite\": {\"texture\": \"assets/worn.png\"}}" });
        return .{ .tmp = tmp, .arena = arena, .session = session };
    }

    pub fn deinit(self: *Game) void {
        self.session.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    /// The file nothing uses is gone, and no other.
    pub fn expectOnlyIdleGone(self: *Game) !void {
        try std.testing.expect(!self.session.project.exists(idle));
        var gone: usize = 0;
        for (&cases) |*case| if (!self.session.project.exists(case.asset)) {
            std.debug.print("{s} is gone, which {s} uses\n", .{ case.asset, case.file });
            gone += 1;
        };
        try std.testing.expectEqual(@as(usize, 0), gone);
    }
};

test "the list of the assets says who uses each, and `asset rm` leaves them" {
    var game = try Game.init(false);
    defer game.deinit();
    const ops = game.session.ops();
    const listed = try ops.listAssets(game.arena.allocator());
    var wrong: usize = 0;
    for (&cases) |*case| {
        const asset = try find(listed, case.asset);
        const is_told = asset.used_by == 1 and std.mem.startsWith(u8, asset.used_in, case.file);
        const is_left = if (ops.removeAsset(.{ .path = case.asset })) |_| false else |err| err == error.InvalidField;
        if (is_told and is_left) continue;
        wrong += 1;
        std.debug.print("{s}: used {d} times, first in \"{s}\", and {s}\n", .{ case.asset, asset.used_by, asset.used_in, if (is_left) "left" else "deleted" });
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
    try std.testing.expectEqual(@as(u32, 0), (try find(listed, idle)).used_by);
    try ops.removeAsset(.{ .path = idle });
    try game.expectOnlyIdleGone();
}

fn find(listed: []const api.AssetSummary, path: []const u8) !*const api.AssetSummary {
    for (listed) |*asset| if (std.mem.eql(u8, asset.path, path)) return asset;
    return error.NotListed;
}

test "`remove_file` leaves the same files, and says who uses each" {
    var game = try Game.init(true);
    defer game.deinit();
    const arena = game.arena.allocator();
    var wrong: usize = 0;
    for (&cases) |*case| {
        const answer = try game.session.agentOps().removeFile(arena, .{ .path = case.asset });
        if (answer.users.len == 1 and std.mem.startsWith(u8, answer.users[0], case.file) and std.mem.indexOf(u8, answer.refused, case.file) != null) continue;
        wrong += 1;
        std.debug.print("{s}: {d} users, \"{s}\"\n", .{ case.asset, answer.users.len, answer.refused });
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
    try std.testing.expectEqualStrings("", (try game.session.agentOps().removeFile(arena, .{ .path = idle })).refused);
    try game.expectOnlyIdleGone();
}

test "a Blender file in assets/ is deleted where Undo brings it back, and nowhere else" {
    var game = try Game.init(true);
    defer game.deinit();
    const arena = game.arena.allocator();
    const ops = game.session.ops();
    const bear = "assets/models/bear.blend";
    try game.session.project.writeFile(bear, "BLENDER");
    try std.testing.expectEqual(@as(u32, 1), (try find(try ops.listAssets(arena), bear)).used_by);
    try std.testing.expectError(error.InvalidField, ops.removeAsset(.{ .path = bear }));
    const answer = try game.session.agentOps().removeFile(arena, .{ .path = bear });
    try std.testing.expectEqualStrings("", answer.refused);
    try std.testing.expect(!game.session.project.exists(bear));
    const root = game.session.project.root;
    const kept = try git_process.run(arena, io, root, &.{ "git", "log", "--all", "--format=%s", "--", bear });
    try std.testing.expect(std.mem.indexOf(u8, kept.stdout, "Kept " ++ bear) != null);
}
