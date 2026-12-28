//! A game's photo mode. Capture only after the tick has finished posing
//! the world. The writer never borrows a session, its Io or its allocator.
const std = @import("std");
const builtin = @import("builtin");
const Session = @import("ops.zig").Session;
const lua = @import("../scripting/photo_bindings.zig");
const album = @import("../runtime/photo_album.zig");
const photo_file = @import("../runtime/photo_file.zig");
const allocator = std.heap.page_allocator;
const log = @import("../util/log.zig").scoped(.ops);

/// Desktop-only services. Headless hosts can render, but never supply
/// Pictures or launch a file manager.
pub const Desktop = struct {
    pictures: *const fn () ?[]const u8,
    reveal: *const fn (std.Io, []const u8) bool,
    sample_budget_ms: u32 = 250,
};

/// A game window can lend its renderer without installing editor tools.
pub const Camera = struct {
    ctx: *anyopaque,
    draw: *const fn (*anyopaque, std.mem.Allocator, *Session, u32, u32) anyerror![]u8,
};

/// The only photo state a game can branch on. Count down at the end of
/// each step, including a step played again, even across a change of level.
pub const Limits = struct {
    save: u8 = 0,
    open: u8 = 0,
    taken: bool = false,

    /// A single simulation step has passed, even during rollback.
    pub fn advance(self: *Limits) void {
        self.save -|= 1;
        self.open -|= 1;
        self.taken = false;
    }
};

/// What a script was told of a photo, and after which step. A match that goes
/// back takes the event out of the queue again, or what the script made of
/// it. The step then runs again without a picture and tells it again.
const Answer = struct {
    frame: u64,
    shot: lua.Request,
    texture: []const u8,
    failure: ?[]const u8,
    has_file: bool,
    name: photo_file.Name = undefined,
    len: usize = 0,
};

pub const State = struct {
    desktop: ?Desktop = null,
    camera: ?Camera = null,
    pending: ?lua.Request = null,
    album: album.Album = .{},
    worker: ?*Write = null,
    limits: Limits = .{},
    /// The starting point for play tests that load the same snapshot again.
    armed: Limits = .{},
    /// A browser game has one thread and no folder to write to.
    works: bool = !builtin.single_threaded,
    /// The last answers. A step gives three at most, and no match goes back
    /// further than `rollback.max_rollback` steps.
    told: [32]?Answer = @splat(null),
    told_next: usize = 0,

    /// The writer can outlive a scene. Give its frame back to it instead
    /// of waiting for a slow disk or notifying the next scene.
    pub fn reset(self: *State) void {
        if (self.worker) |job| {
            job.notify = false;
            self.releaseSlot(job);
        }
        self.album.deinit();
        self.pending = null;
        self.limits = .{};
        self.told = @splat(null);
    }

    // A preview may replace an image whose bytes are still being read.
    // Move ownership back to its writer without touching those bytes.
    fn releaseSlot(self: *State, job: *Write) void {
        const slot = job.slot orelse return;
        self.album.images[slot] = null;
        job.slot = null;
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

/// Only an interactive window can trade extra samples for responsiveness.
pub fn sampleBudgetMs(session: *Session) ?u32 {
    return (desktop(session) orelse return null).sample_budget_ms;
}

const max_side = 4096;
const max_area = max_side * 2304;

fn fitWindow(shot: *lua.Request, width: u32, height: u32) void {
    // A minimized window can be empty. Its size must never change the
    // script's answer. Use wide products even for a host's largest viewport.
    const wide: f64 = @floatFromInt(@max(width, 1));
    const high: f64 = @floatFromInt(@max(height, 1));
    const scale = @min(1, max_side / @max(wide, high), @sqrt(max_area / (wide * high)));
    shot.width = @max(1, @as(u32, @intFromFloat(wide * scale)));
    shot.height = @max(1, @as(u32, @intFromFloat(high * scale)));
}

/// Decide first. No device, file, clock or work in progress has a vote.
/// Only the original step may cause an effect outside the simulation.
pub fn request(ctx: *anyopaque, options: ?lua.Request) ?[]const u8 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    const state = &session.photos;
    const limits = &state.limits;
    var shot = options orelse {
        if (limits.open != 0) return "Wait 120 steps between folder requests";
        limits.open = 120;
        if (!builtin.single_threaded and !session.resimulating) {
            if (desktop(session)) |window| showFolder(session, window) catch |err| {
                log.warn("photo folder: {s}", .{photo_file.reason(err)});
            };
        }
        return null;
    };
    if (limits.taken) return "Only one photo per step";
    if (shot.save and limits.save != 0) return "Wait 60 steps between saved photos";
    if (shot.width == 0 and shot.height == 0) fitWindow(&shot, session.ui_width, session.ui_height);
    if (shot.width == 0 or shot.height == 0 or shot.width > max_side or shot.height > max_side or
        shot.width * shot.height > max_area) return "Photo too large or empty (up to 4096 pixels per side and 9437184 pixels total)";
    limits.taken = true;
    if (shot.save) limits.save = 60;
    if (!session.resimulating) state.pending = shot;
    return null;
}

// Ask SDL for the folder on the main thread. The worker owns the path,
// including the game name, and can outlive both the scene and the session.
fn showFolder(session: *Session, window: Desktop) !void {
    const base = window.pictures() orelse return error.FileNotFound;
    var buffer: [@import("../package/name.zig").max_len]u8 = undefined;
    const name = photo_file.gameFolder(&buffer, session.project.manifest().name);
    const path = try std.fs.path.join(allocator, &.{ base, name });
    errdefer allocator.free(path);
    const worker = try std.Thread.spawn(.{}, openFolder, .{ window, path });
    worker.detach();
}

fn openFolder(window: Desktop, path: []u8) void {
    defer allocator.free(path);
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    @import("../util/blocking_io.zig").inheritProcessEnviron(&threaded);
    const io = threaded.io();
    const location = photo_file.Location{ .base = std.fs.path.dirname(path) orelse return, .game = std.fs.path.basename(path) };
    var dir = location.open(io) catch |err| {
        log.warn("photo folder: {s}", .{photo_file.reason(err)});
        return;
    };
    dir.close(io);
    if (!window.reveal(io, path)) log.warn("Could not open the photo folder", .{});
}

fn answer(session: *Session, shot: lua.Request, file: ?[]const u8, texture: []const u8, failure: ?[]const u8) void {
    const scripts = session.scripts orelse return;
    const state = &session.photos;
    var kept = Answer{ .frame = session.frame, .shot = shot, .texture = texture, .failure = failure, .has_file = file != null };
    if (file) |name| {
        kept.len = name.len;
        @memcpy(kept.name[0..name.len], name);
    }
    state.told[state.told_next] = kept;
    state.told_next = (state.told_next + 1) % state.told.len;
    lua.deliver(scripts, shot, file, texture, failure);
}

fn answerAgain(session: *Session) void {
    const scripts = session.scripts orelse return;
    const state = &session.photos;
    for (0..state.told.len) |past| {
        const kept = &(state.told[(state.told_next + past) % state.told.len] orelse continue);
        if (kept.frame != session.frame) continue;
        lua.deliver(scripts, kept.shot, if (kept.has_file) kept.name[0..kept.len] else null, kept.texture, kept.failure);
    }
}

/// Finish the previous write or take this tick's picture. Scratch hosts
/// run to completion for a deterministic event on the very next step.
pub fn finishFrame(session: *Session) void {
    if (session.resimulating) return answerAgain(session);
    const state = &session.photos;
    if (!state.works) {
        // The request was accepted, so the script waits for an answer.
        const shot = state.pending orelse return;
        state.pending = null;
        answer(session, shot, "", "", "Photos are unavailable in a browser game");
        return;
    }
    if (builtin.single_threaded) return;
    if (state.worker) |job| {
        if (job.done.load(.acquire)) finish(session, job);
    }
    const shot = state.pending orelse return;
    defer state.pending = null;
    capture(session, shot) catch |err| answer(session, shot, "", "", photo_file.reason(err));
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
    if (state.worker) |writing| {
        if (writing.slot == state.album.next) state.releaseSlot(writing);
    }
    job.slot = state.album.next;
    const texture = state.album.keep(.{ .pixels = pixels, .width = shot.width, .height = shot.height });
    answer(session, shot, null, texture, null);
    if (!shot.save) {
        job.destroy(); // The album has the pixels.
    } else if (host != null) {
        if (state.worker != null) return error.PreviousPhotoStillSaving;
        job.thread = try std.Thread.spawn(.{}, Write.run, .{job});
        state.worker = job;
    } else {
        job.write(session.io);
        finish(session, job);
    }
}

fn finish(session: *Session, job: *Write) void {
    defer job.destroy();
    if (session.photos.worker == job) session.photos.worker = null;
    if (!job.notify) return;
    if (job.failure) |why| return answer(session, job.shot, "", "", why);
    const texture = if (job.slot) |slot| album.names[slot] else "";
    answer(session, job.shot, job.name[0..job.len], texture, null);
}

const Write = struct {
    arena: std.heap.ArenaAllocator = .init(allocator),
    location: photo_file.Location = undefined,
    shot: lua.Request,
    pixels: ?[]u8 = null,
    /// Owner-thread only. While set, the album owns the immutable pixels.
    slot: ?usize = null,
    notify: bool = true,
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
