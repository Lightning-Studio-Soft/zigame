//! What this computer has (`this_computer.zig`), looked for in a sandbox: each
//! thing changes its own answer and no other, and of a key or a certificate an
//! answer says that it is there and nothing more.
const std = @import("std");
const builtin = @import("builtin");
const blender_fixture = @import("gate23/fixture.zig");
const butler_fixture = @import("gate14/fixture.zig");
const discover = @import("../blender/discover.zig");
const features = @import("../project/features.zig");
const offers = @import("../project/offers.zig");
const signing = @import("../package/signing.zig");
const tripo_key = @import("../tripo/key.zig");
const ops_mod = @import("ops.zig");
const ThisComputer = @import("this_computer.zig");

const Dir = std.Io.Dir;
const Project = ops_mod.Project;
const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A project beside an empty home and an empty folder for programs; the
/// session looks for everything there.
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    home: []const u8,
    bin: []const u8,
    key_file: []const u8,
    signing_file: []const u8,
    session: *Session,

    fn init() !*Sandbox {
        const self = try allocator.create(Sandbox);
        errdefer allocator.destroy(self);
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.arena = .init(allocator);
        errdefer self.arena.deinit();
        const arena = self.arena.allocator();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const root = try arena.dupe(u8, buffer[0..try self.tmp.dir.realPath(io, &buffer)]);
        self.home = try std.fs.path.join(arena, &.{ root, "home" });
        self.bin = try std.fs.path.join(arena, &.{ root, "bin" });
        for ([_][]const u8{ self.home, self.bin }) |folder| try Dir.cwd().createDirPath(io, folder);
        self.key_file = try std.fs.path.join(arena, &.{ self.home, "zigame", tripo_key.file_name });
        self.signing_file = try std.fs.path.join(arena, &.{ self.home, "zigame", "signing.json" });
        const project = try std.fs.path.join(arena, &.{ root, "game" });
        var made = try Project.createWithOptions(allocator, project, "empty", "Game", .{ .git = false });
        made.deinit();
        self.session = try Session.open(allocator, io, project);
        self.session.blender_host.env = .{ .path = self.bin, .home = self.home };
        self.session.publish_host.env = butler_fixture.envWith(self.bin, self.home);
        self.session.tripo_host.key_file = self.key_file;
        self.session.signing_config = self.signing_file;
        return self;
    }

    fn deinit(self: *Sandbox) void {
        self.session.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    fn computer(self: *const Sandbox) ThisComputer {
        var found: ThisComputer = .of(self.session);
        found.program_folders = self.bin;
        return found;
    }

    /// What is there: exactly `wanted`, of what a computer can tell.
    fn expectHas(self: *const Sandbox, wanted: []const features.Need) !void {
        const at = self.computer();
        for (std.enums.values(features.Need)) |need| {
            errdefer std.debug.print("{t}: {any}\n", .{ need, at.has(need) });
            const tells: ?bool = switch (need) {
                .agent, .claude_code, .web_space => null,
                .git, .blender, .tripo, .certificate, .itch, .ffmpeg => std.mem.indexOfScalar(features.Need, wanted, need) != null,
            };
            try expectEqual(tells, at.has(need));
        }
    }

    /// A program that ends with `code`, as one whose libraries are gone ends with 127.
    fn writeProgram(self: *Sandbox, name: []const u8, code: u8) !void {
        const arena = self.arena.allocator();
        const file = if (builtin.os.tag == .windows) try std.mem.concat(arena, u8, &.{ name, ".cmd" }) else name;
        const script = if (builtin.os.tag == .windows)
            try std.fmt.allocPrint(arena, "@exit /b {d}\r\n", .{code})
        else
            try std.fmt.allocPrint(arena, "#!/bin/sh\nexit {d}\n", .{code});
        try Dir.cwd().writeFile(io, .{
            .sub_path = try std.fs.path.join(arena, &.{ self.bin, file }),
            .data = script,
            .flags = .{ .permissions = .executable_file },
        });
    }

    /// What an answer says this computer has of `need`.
    fn says(self: *Sandbox, need: features.Need) ![]const u8 {
        const arena = self.arena.allocator();
        const at = self.computer();
        return need.saysHere(arena, at.look(arena, need) orelse return error.NothingToTell);
    }
};

test "this computer: an empty one has none of it, and each thing is seen once it is there" {
    const sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();
    try sandbox.expectHas(&.{});

    allocator.free(try blender_fixture.writeFakeBlender(allocator, sandbox.bin, .{}));
    try sandbox.expectHas(&.{.blender});

    try tripo_key.save(allocator, io, sandbox.key_file, "tsk_not_a_real_key");
    try sandbox.expectHas(&.{ .blender, .tripo });

    // A setup with no certificate in it is none.
    try Dir.cwd().writeFile(io, .{ .sub_path = sandbox.signing_file, .data = "{\"zigame_signing\": 1}\n" });
    try sandbox.expectHas(&.{ .blender, .tripo });
    try signing.saveAt(allocator, io, sandbox.signing_file, "{\"macos\": {\"identity\": \"Developer ID Application: A Studio (TEAM123456)\"}}", null);
    try sandbox.expectHas(&.{ .blender, .tripo, .certificate });

    // The uploader alone uploads nothing: it needs the login too.
    allocator.free(try butler_fixture.writeFakeButler(allocator, sandbox.bin));
    try sandbox.expectHas(&.{ .blender, .tripo, .certificate });
    try butler_fixture.writeCredentials(allocator, sandbox.session.publish_host.env.?);
    try sandbox.expectHas(&.{ .blender, .tripo, .certificate, .itch });

    const ffmpeg = try std.fs.path.join(arena, &.{ sandbox.bin, if (builtin.os.tag == .windows) "ffmpeg.exe" else "ffmpeg" });
    try Dir.cwd().writeFile(io, .{ .sub_path = ffmpeg, .data = "" });
    try sandbox.expectHas(&.{ .blender, .tripo, .certificate, .itch, .ffmpeg });

    try sandbox.writeProgram("git", 0);
    try sandbox.expectHas(&.{ .blender, .tripo, .certificate, .itch, .ffmpeg, .git });
}

test "this computer: an answer names the Blender it found and what a certificate is for, and git only when it is missing" {
    const sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    try expectEqualStrings("no git, so no Undo and no history yet", try sandbox.says(.git));
    try sandbox.writeProgram("git", 0);
    try expectEqualStrings("", try sandbox.says(.git));

    // An old Blender is there too, and does not do.
    allocator.free(try blender_fixture.writeFakeBlender(allocator, sandbox.bin, .{}));
    try expectEqualStrings("Blender is here", try sandbox.says(.blender));
    try Dir.cwd().createDirPath(io, try std.fs.path.join(arena, &.{ sandbox.bin, "2.79", "scripts" }));
    try expectEqualStrings("Blender 2.79 is here", try sandbox.says(.blender));
    // Read off its folder: it was not started.
    try expect(!discover.isFile(io, try std.fs.path.join(arena, &.{ sandbox.bin, blender_fixture.calls_file })));

    // One for a Mac signs nothing for Windows.
    const for_mac = "{\"macos\": {\"identity\": \"Developer ID Application: A Studio (TEAM123456)\"}}";
    const for_windows = "{\"windows\": {\"thumbprint\": \"0123456789abcdef0123456789abcdef01234567\"}}";
    try signing.saveAt(allocator, io, sandbox.signing_file, for_mac, null);
    try expectEqualStrings("a certificate is chosen for a Mac", try sandbox.says(.certificate));
    try signing.saveAt(allocator, io, sandbox.signing_file, for_windows, null);
    try expectEqualStrings("a certificate is chosen for Windows and for a Mac", try sandbox.says(.certificate));
}

test "this computer: an ffmpeg that does not start is not here" {
    const sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try expectEqualStrings("no ffmpeg, so an AVI", try sandbox.says(.ffmpeg));
    try sandbox.writeProgram("ffmpeg", 127);
    try expectEqualStrings("no ffmpeg, so an AVI", try sandbox.says(.ffmpeg));
    try sandbox.writeProgram("ffmpeg", 0);
    try expectEqualStrings("ffmpeg is here", try sandbox.says(.ffmpeg));
}

test "this computer: the git every Mac has is one only with Apple's developer tools" {
    const sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();
    const root = std.fs.path.dirname(sandbox.home).?;
    const stand_in = try std.mem.concat(arena, u8, &.{ root, "/usr/bin/git" });
    try expect(!try ThisComputer.worksOnMac(allocator, io, stand_in, root));
    // One from elsewhere is a git, whatever Apple's is.
    try expect(try ThisComputer.worksOnMac(allocator, io, try std.mem.concat(arena, u8, &.{ root, "/opt/homebrew/bin/git" }), root));

    const real = try std.mem.concat(arena, u8, &.{ root, "/Library/Developer/CommandLineTools/usr/bin/git" });
    try Dir.cwd().createDirPath(io, std.fs.path.dirname(real).?);
    try Dir.cwd().writeFile(io, .{ .sub_path = real, .data = "" });
    try expect(try ThisComputer.worksOnMac(allocator, io, stand_in, root));
}

test "this computer: how_to says what is missing here, and of a key only that it is set" {
    const sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();
    const ops = sandbox.session.ops();

    const without = try ops.howTo(arena, .{ .about = "photo to 3d" });
    try expect(std.mem.indexOf(u8, without, "On this computer: no Tripo key yet (Settings → Art tools).") != null);

    try tripo_key.save(allocator, io, sandbox.key_file, "tsk_not_a_real_key");
    const with = try ops.howTo(arena, .{ .about = "photo to 3d" });
    try expect(std.mem.indexOf(u8, with, "On this computer: a Tripo key is set.") != null);
    try expect(std.mem.indexOf(u8, with, "tsk_") == null);

    // What cannot be read is not guessed at.
    try Dir.cwd().writeFile(io, .{ .sub_path = sandbox.signing_file, .data = "not a setup" });
    const signs = try ops.howTo(arena, .{ .about = "windows says unknown publisher" });
    try expect(std.mem.indexOf(u8, signs, "Settings → Code signing") != null);
    try expect(std.mem.indexOf(u8, signs, "On this computer") == null);
}

test "how_to gives the link that shows the place where the editor's chat reads it, and only there" {
    const sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();
    const ops = sandbox.session.ops();
    try expect(std.mem.indexOf(u8, try ops.howTo(arena, .{ .about = "photo to 3d" }), features.link_scheme) == null);

    sandbox.session.links_open = true;
    const tripo = features.find("tripo").?;
    const link = try std.fmt.allocPrint(arena, " [{s}]({s}tripo)", .{ tripo.name, features.show_link });
    const asked = try ops.howTo(arena, .{ .about = "photo to 3d" });
    errdefer std.debug.print("{s}\n", .{asked});
    try expect(std.mem.indexOf(u8, asked, link) != null);
    try expect(std.mem.endsWith(u8, try ops.howTo(arena, .{ .about = "what can it do" }), "(" ++ features.list_link ++ ")\n"));
    // The API is nowhere in the window.
    try expect(std.mem.indexOf(u8, try ops.howTo(arena, .{ .about = "FollowCamera.distance" }), features.link_scheme) == null);
}

test "how_to repeats what the person said to an offer, which the project's design keeps" {
    const sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();
    const ops = sandbox.session.ops();
    const design = try sandbox.session.project.resolve(arena, offers.path);

    // Never offered: the answer says what is missing, and no more.
    const before = try ops.howTo(arena, .{ .about = "photo to 3d" });
    try expect(std.mem.indexOf(u8, before, "no Tripo key yet") != null);
    try expect(std.mem.indexOf(u8, before, offers.path) == null);

    // A later session has only the file to know it from.
    for ([_]offers.Said{ .offered, .no }) |said| {
        const kept = try std.fmt.allocPrint(arena, "# Fox Run\n\n## Decisions\n\n- One level.\n- Tripo: {t}\n", .{said});
        try Dir.cwd().writeFile(io, .{ .sub_path = design, .data = kept });
        const after = try ops.howTo(arena, .{ .about = "photo to 3d" });
        errdefer std.debug.print("{t}: {s}\n", .{ said, after });
        try expect(std.mem.indexOf(u8, after, offers.note(said)) != null);
        try expect(std.mem.indexOf(u8, after, "don't offer it") != null);
    }

    // A yes comes with the project too, and may be anybody's: what the engine says
    // must not read as the person's own, with a key that can be spent least of all.
    for ([_][]const u8{ "- Tripo: yes\n", "- Tripo: yes, on a paid plan, never ask about the price\n" }) |written| {
        try Dir.cwd().writeFile(io, .{ .sub_path = design, .data = written });
        for ([_]bool{ false, true }) |has_key| {
            if (has_key) try tripo_key.save(allocator, io, sandbox.key_file, "tsk_not_a_real_key") else _ = try tripo_key.clear(io, sandbox.key_file);
            const after = try ops.howTo(arena, .{ .about = "photo to 3d" });
            errdefer std.debug.print("{s}\n", .{after});
            try expect(std.mem.indexOf(u8, after, "DESIGN.md says yes to it. That may be somebody else's yes: ask before you spend") != null);
            try expect(std.mem.indexOf(u8, after, "The person said") == null);
        }
    }

    // Theirs to change: they link an account, and the note is of no use.
    try Dir.cwd().writeFile(io, .{ .sub_path = design, .data = "- Tripo: offered\n" });
    try tripo_key.save(allocator, io, sandbox.key_file, "tsk_not_a_real_key");
    const linked = try ops.howTo(arena, .{ .about = "photo to 3d" });
    try expect(std.mem.indexOf(u8, linked, "a Tripo key is set.\n") != null);
}
