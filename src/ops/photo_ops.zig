//! A game's photo mode. Capture only after the tick has finished posing
//! the world. The writer never borrows a session, its Io or its allocator.
const std = @import("std");
const builtin = @import("builtin");
const Session = @import("ops.zig").Session;
const lua = @import("../scripting/photo_bindings.zig");
const album = @import("../runtime/photo_album.zig");
const photo_file = @import("../runtime/photo_file.zig");
const allocator = std.heap.page_allocator;

/// Desktop-only services. Headless hosts can render, but never supply
/// Pictures or launch a file manager.
pub const Desktop = struct {
    pictures: *const fn () ?[]const u8,
    reveal: *const fn ([]const u8) bool,
};

/// A game window can lend its renderer without installing editor tools.
pub const Camera = struct {
    ctx: *anyopaque,
    draw: *const fn (*anyopaque, std.mem.Allocator, *Session, u32, u32) anyerror![]u8,
};

pub const State = struct {
    desktop: ?Desktop = null,
    camera: ?Camera = null,
    pending: ?lua.Request = null,
    album: album.Album = .{},
    worker: ?*Write = null,
    last_shot: ?i64 = null,
    last_live_shot: ?i64 = null,
    last_open: ?i64 = null,

    /// The writer can outlive a scene. Give its frame back to it instead
    /// of waiting for a slow disk or notifying the next scene.
    pub fn reset(self: *State) void {
        if (self.worker) |job| if (job.slot) |slot| {
            self.album.images[slot] = null;
            job.slot = null;
        };
        self.album.deinit();
        self.pending = null;
        self.last_shot = null;
    }

    /// Only closing the session waits for a writer.
    pub fn deinit(self: *State) void {
        self.reset();
        if (self.worker) |job| job.destroy();
        self.worker = null;
    }
};

fn desktop(session: *Session) ?Desktop {
    if (!session.interactive_play or !session.trusted or session.agent_run or
        session.gameflow.scratch or session.watching != null or session.players.watched or session.play_tests.start != null) return null;
    return session.photos.desktop;
}

/// Called from the game script. Deferring the render also prevents any
/// re-entry into the script while reading the camera and laying out UI.
pub fn request(ctx: *anyopaque, options: ?lua.Request) ?[]const u8 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    if (builtin.single_threaded or session.resimulating) return "Photos are unavailable in this run";
    const state = &session.photos;
    const host = desktop(session);
    const now = if (host != null) std.Io.Timestamp.now(session.io, .awake).toMilliseconds() else @as(i64, @intCast(session.frame * 1000 / 60));
    var shot = options orelse {
        const window = host orelse return "The photo folder can only open in a game window";
        if (state.last_open) |last| if (now - last < 2000) return "Wait before opening the folder again";
        state.last_open = now;
        const base = window.pictures() orelse return "The Pictures folder is missing";
        var buffer: [@import("../package/name.zig").max_len]u8 = undefined;
        const name = photo_file.gameFolder(&buffer, session.project.manifest().name);
        const location = photo_file.Location{ .base = base, .game = name };
        var dir = location.open(session.io) catch |err| return photo_file.reason(err);
        defer dir.close(session.io);
        const path = std.fs.path.join(allocator, &.{ base, name }) catch return "Out of memory";
        defer allocator.free(path);
        return if (window.reveal(path)) null else "Could not open the photo folder";
    };
    if (state.pending != null or state.worker != null) return "A photo is already in progress";
    const last_shot = if (host != null) &state.last_live_shot else &state.last_shot;
    if (shot.save) if (last_shot.*) |last| if (now - last < 1000) return "Wait a second between photos";
    if (shot.width == 0) {
        shot.width = session.ui_width;
        shot.height = session.ui_height;
    }
    if (shot.width == 0 or shot.height == 0 or shot.width > 4096 or shot.height > 4096 or
        shot.width * shot.height > 4096 * 2304) return "Photo too large or empty (up to 4096 pixels per side and 9437184 pixels total)";
    if (shot.save) last_shot.* = now;
    state.pending = shot;
    return null;
}

/// Finish the previous write or take this tick's picture. Scratch hosts
/// run to completion for a deterministic event on the very next step.
pub fn finishFrame(session: *Session) void {
    if (builtin.single_threaded or session.resimulating) return;
    const state = &session.photos;
    if (state.worker) |job| {
        if (job.done.load(.acquire)) finish(session, job);
        return;
    }
    const shot = state.pending orelse return;
    defer state.pending = null;
    capture(session, shot) catch |err| {
        if (session.scripts) |scripts| lua.deliver(scripts, shot, "", "", photo_file.reason(err));
    };
}

fn capture(session: *Session, shot: lua.Request) !void {
    const state = &session.photos;
    const host = desktop(session);
    const job = try allocator.create(Write);
    job.* = .{ .shot = shot, .seconds = @intCast(@max(0, std.Io.Timestamp.now(session.io, .real).toSeconds())) };
    errdefer job.destroy();
    const arena = job.arena.allocator();
    if (!shot.save) {} else if (host) |window| {
        const base = window.pictures() orelse return error.FileNotFound;
        var buffer: [@import("../package/name.zig").max_len]u8 = undefined;
        const name = photo_file.gameFolder(&buffer, session.project.manifest().name);
        job.location = .{ .base = try arena.dupe(u8, base), .game = try arena.dupe(u8, name) };
    } else job.location = .{ .base = try arena.dupe(u8, session.project.root) };

    const previous = session.picture;
    session.picture = .player;
    defer session.picture = previous;
    const pixels = if (state.camera) |camera|
        try camera.draw(camera.ctx, allocator, session, shot.width, shot.height)
    else pixels: {
        @import("run_tests_ops.zig").startRenderer(session);
        const renderer = session.renderer orelse return error.NoRenderer;
        break :pixels try renderer.renderSession(allocator, session, .game, shot.width, shot.height);
    };
    job.pixels = pixels;
    if (pixels.len != shot.width * shot.height * 4) return error.BadPhotoSize;
    if (shot.pointer) if (session.scripts) |scripts| {
        drawPointer(pixels, shot, scripts.input.axis("MouseX"), scripts.input.axis("MouseY"), session.ui_width, session.ui_height);
    };
    job.slot = state.album.next;
    const texture = state.album.keep(.{ .pixels = pixels, .width = shot.width, .height = shot.height });
    if (session.scripts) |scripts| lua.deliver(scripts, shot, null, texture, null);
    if (!shot.save) {
        job.destroy(); // The album has the pixels.
    } else if (host != null) {
        job.thread = try std.Thread.spawn(.{}, Write.run, .{job});
        state.worker = job;
    } else {
        job.write(session.io);
        finish(session, job);
    }
}

fn finish(session: *Session, job: *Write) void {
    defer job.destroy();
    session.photos.worker = null;
    const slot = job.slot orelse return;
    const scripts = session.scripts orelse return;
    if (job.failure) |why| return lua.deliver(scripts, job.shot, "", "", why);
    lua.deliver(scripts, job.shot, job.name[0..job.len], album.names[slot], null);
}

const Write = struct {
    arena: std.heap.ArenaAllocator = .init(allocator),
    location: photo_file.Location = undefined,
    shot: lua.Request,
    pixels: ?[]u8 = null,
    /// Owner-thread only. While set, the album owns the immutable pixels.
    slot: ?usize = null,
    seconds: u64,
    name: photo_file.Name = undefined,
    len: usize = 0,
    failure: ?[]const u8 = null,
    done: std.atomic.Value(bool) = .init(false),
    thread: ?(if (builtin.single_threaded) void else std.Thread) = null,

    fn run(self: *Write) void {
        defer self.done.store(true, .release);
        var threaded: std.Io.Threaded = .init(allocator, .{});
        defer threaded.deinit();
        self.write(threaded.io());
    }

    fn write(self: *Write, io: std.Io) void {
        const saved = photo_file.write(io, self.location, self.shot.width, self.shot.height, self.pixels.?, self.seconds, &self.name) catch |err| {
            self.failure = photo_file.reason(err);
            return;
        };
        self.len = saved.len;
    }

    fn destroy(self: *Write) void {
        if (comptime !builtin.single_threaded) if (self.thread) |thread| thread.join();
        if (self.slot == null) if (self.pixels) |pixels| allocator.free(pixels);
        self.arena.deinit();
        allocator.destroy(self);
    }
};

// The OS cursor is never part of a game render. Draw a small outlined
// arrow at the game's own pointer, in the requested frame's coordinates.
fn drawPointer(pixels: []u8, shot: lua.Request, mouse_x: f32, mouse_y: f32, width: u32, height: u32) void {
    if (width == 0 or height == 0 or !(mouse_x >= 0 and mouse_y >= 0 and mouse_x < @as(f32, @floatFromInt(width)) and mouse_y < @as(f32, @floatFromInt(height)))) return;
    const left: usize = @intFromFloat(mouse_x * @as(f32, @floatFromInt(shot.width)) / @as(f32, @floatFromInt(width)));
    const top: usize = @intFromFloat(mouse_y * @as(f32, @floatFromInt(shot.height)) / @as(f32, @floatFromInt(height)));
    const scale = @max(1, shot.height / 720);
    for (0..@min(shot.height -| top, 16 * scale)) |row| {
        const edge = @min(row * 3 / 4, (16 * scale - row) * 2);
        for (0..@min(shot.width -| left, edge + 1)) |column| {
            const offset = ((top + row) * shot.width + left + column) * 4;
            const shade: u8 = if (column < scale or edge - column < scale) 0 else 255;
            pixels[offset..][0..4].* = .{ shade, shade, shade, 255 };
        }
    }
}
