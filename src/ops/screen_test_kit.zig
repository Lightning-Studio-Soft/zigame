//! **A game with screens, for a test**: a small project on disk, opened and
//! playing, whose screens are pressed the way a person presses them (the same
//! injected input a replay uses). Test code only.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const Timeline = @import("../components/mod.zig").Timeline;
const ui = @import("../ui/mod.zig");
const World = @import("../ecs/world.zig").World;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;

/// One file of the project, by its project-relative path.
pub const File = struct { path: []const u8, text: []const u8 };

/// The start scene with one entity: `Game`, carrying `components` (the inside
/// of a components object) beside a camera.
pub fn gameScene(comptime components: []const u8) []const u8 {
    return "{\"zigame_scene\":1,\"entities\":[" ++
        "{\"id\":0,\"name\":\"Camera\",\"components\":{\"Transform\":{\"position\":[0,2,6]},\"Camera\":{}}}," ++
        "{\"id\":1,\"name\":\"Game\",\"components\":{" ++ components ++ "}}]}";
}

pub const Kit = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    /// The `empty` template with `files` written over it, playing, no screen up.
    pub fn init(files: []const File) !Kit {
        return initSized(files, 1920, 1080);
    }

    pub fn initSized(files: []const File, width: u32, height: u32) !Kit {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Screens", .{ .git = false });
        {
            errdefer project.deinit();
            for (files) |file| try project.writeFile(file.path, file.text);
        }
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        session.ui_width = width;
        session.ui_height = height;
        try session.ops().setPlayState(.playing);
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    pub fn deinit(self: *Kit) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Save a file of the project by hand, whole as an editor does, and let the
    /// session see it: two scans of its watcher (seen, then settled) and a pump.
    pub fn save(self: *Kit, rel: []const u8, text: []const u8) !void {
        const io = std.testing.io;
        const path = try std.fs.path.join(allocator, &.{ self.root, rel });
        defer allocator.free(path);
        const staged = try std.fs.path.join(allocator, &.{ self.root, ".zigame-test-save" });
        defer allocator.free(staged);
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = staged, .data = text });
        try std.Io.Dir.cwd().rename(staged, std.Io.Dir.cwd(), path, io);
        const watcher = self.session.watcher orelse return error.NoWatcher;
        watcher.scanOnce();
        watcher.scanOnce();
        _ = self.session.pump();
    }

    pub fn show(self: *Kit, name: []const u8) !void {
        try self.session.ops().showScreen(.{ .name = name });
    }

    /// A film begins that has the picture for itself, for longer than any test: the entity
    /// that plays it (`timeline_control.stop` ends it).
    pub fn film(self: *Kit) !api.Entity {
        const path = "timelines/kit.timeline.json";
        try self.session.project.writeFile(path,
            \\{ "length": 600, "shots": [ { "at": 0, "position": [0, 2, 9], "look_point": [0, 0, 0] } ] }
        );
        const entity = try self.session.world.createNamedEntity("Kit film");
        var line: Timeline = .{ .state = .playing };
        line.setFile(path);
        try self.session.world.setComponent(entity, Timeline, line);
        try self.step(2);
        return entity;
    }

    pub fn shown(self: *Kit, name: []const u8) bool {
        return self.session.screens.isShown(name);
    }

    pub fn step(self: *Kit, frames: u32) !void {
        try self.session.ops().step(frames);
    }

    pub fn inject(self: *Kit, request: api.InjectInputRequest) !void {
        try self.session.ops().injectInput(request);
    }

    /// Press `request` for `frames` stepped frames and let it go: a tap.
    pub fn tap(self: *Kit, request: api.InjectInputRequest, frames: u32) !void {
        var press = request;
        press.phase = .press;
        press.frames = frames;
        try self.inject(press);
        try self.step(frames + 2);
    }

    /// What a script of the game's answers to `source`, as JSON.
    pub fn expectLua(self: *Kit, source: []const u8, wanted: []const u8) !void {
        var result = try self.session.ops().runLua(allocator, .{ .source = source });
        defer result.deinit();
        if (result.err.len != 0) std.debug.print("{s}: {s}\n", .{ source, result.err });
        try std.testing.expectEqualStrings(wanted, result.value_json);
    }

    /// The focused widget's name on `screen`, "" when it has none.
    pub fn focus(self: *Kit, screen: []const u8) []const u8 {
        const instance = self.session.screens.find(screen) orelse return "";
        return instance.world.getName(instance.focus) orelse "";
    }
};

/// What `check` says about the screen at `path` (its `Screen` as `screen` says it, `widgets` under its root) in a game of
/// `files`, a line each, in order. The caller frees it.
pub fn saidOf(files: []const File, path: []const u8, screen: []const u8, widgets: []const u8) ![]u8 {
    const text = try std.fmt.allocPrint(allocator, "{{\"zigame_scene\":1,\"entities\":[{{\"id\":0,\"name\":\"Root\",\"components\":{{\"Screen\":{s}}}}},{s}]}}", .{ screen, widgets });
    defer allocator.free(text);
    const all = try std.mem.concat(allocator, File, &.{ files, &.{.{ .path = path, .text = text }} });
    defer allocator.free(all);
    var kit = try Kit.init(all);
    defer kit.deinit();
    const result = try kit.session.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (result.diagnostics) |diagnostic| {
        if (std.mem.eql(u8, diagnostic.path orelse "", path)) try out.print(allocator, "{s}\n", .{diagnostic.message});
    }
    return out.toOwnedSlice(allocator);
}
