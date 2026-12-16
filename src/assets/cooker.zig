//! **Compressed textures made beside the game** (docs/ASSETS.md → "Compressed
//! textures"): a project's pictures the first time it is opened, on one thread
//! of its own, so a load never waits behind one.
//!
//! What it makes goes to the project's `.zigame/cooked/` and nowhere else; the
//! cache is told, and loads the file again the way a hot reload does. A file is
//! tried once, whatever came of it, until it changes.
const std = @import("std");
const builtin = @import("builtin");
const decode = @import("decode.zig");
const import_settings = @import("import_settings.zig");
const loader_mod = @import("loader.zig");
const texture_cook = @import("texture_cook.zig");

const Allocator = std.mem.Allocator;

/// A build without threads has nowhere to make any.
pub const available = loader_mod.available;

/// Whether a host should: a Debug build takes a minute where others take a second.
pub const worthwhile = available and builtin.mode != .debug;

pub const Cooker = struct {
    allocator: Allocator,
    loader: *loader_mod.Loader,
    stop: std.atomic.Value(bool) = .init(false),
    /// What was asked for, by `nameOf`.
    tried: std.StringHashMapUnmanaged(void) = .empty,

    /// On the heap: the jobs hold its address.
    pub fn create(allocator: Allocator) ?*Cooker {
        const self = allocator.create(Cooker) catch return null;
        const loader = loader_mod.Loader.create(allocator) catch {
            allocator.destroy(self);
            return null;
        };
        self.* = .{ .allocator = allocator, .loader = loader };
        return self;
    }

    /// Leaves the picture it is on unfinished.
    pub fn destroy(self: *Cooker) void {
        self.stop.store(true, .monotonic);
        self.loader.stop();
        while (self.loader.takeQueued()) |node| Job.of(node).destroy();
        while (self.loader.takeDone()) |node| Job.of(node).destroy();
        self.loader.destroy();
        var names = self.tried.keyIterator();
        while (names.next()) |name| self.allocator.free(name.*);
        self.tried.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Make the blocks of the picture at `key` worn as `role`, or of every
    /// picture of the model there (null).
    pub fn want(self: *Cooker, role: ?texture_cook.Role, key: []const u8, absolute: []const u8, reader: decode.Reader, settings: import_settings.Settings) void {
        const name = nameOf(self.allocator, role, key) catch return;
        const entry = self.tried.getOrPut(self.allocator, name) catch return self.allocator.free(name);
        if (entry.found_existing) return self.allocator.free(name);
        const job = self.allocator.create(Job) catch return;
        job.* = .{ .cooker = self, .role = role, .key = &.{}, .absolute = &.{}, .reader = reader, .settings = settings };
        job.key = self.allocator.dupe(u8, key) catch return job.destroy();
        job.absolute = self.allocator.dupe(u8, absolute) catch return job.destroy();
        self.loader.submit(&job.node);
    }

    /// The file at `key` changed: what was made of it says nothing now.
    pub fn forget(self: *Cooker, key: []const u8) void {
        for ([_]?texture_cook.Role{ null, .color, .numbers, .normal }) |role| {
            const name = nameOf(self.allocator, role, key) catch return;
            defer self.allocator.free(name);
            if (self.tried.fetchRemove(name)) |removed| self.allocator.free(removed.key);
        }
    }

    fn nameOf(allocator: Allocator, role: ?texture_cook.Role, key: []const u8) error{OutOfMemory}![]u8 {
        return std.fmt.allocPrint(allocator, "{s} {s}", .{ if (role) |worn| @tagName(worn) else "model", key });
    }

    /// A finished file something was made of. `destroy` it.
    pub fn takeMade(self: *Cooker) ?*Job {
        while (self.loader.takeDone()) |node| {
            const job = Job.of(node);
            if (job.made) return job;
            job.destroy();
        }
        return null;
    }
};

pub const Job = struct {
    node: loader_mod.Job = .{ .run = run },
    cooker: *Cooker,
    role: ?texture_cook.Role,
    key: []u8,
    absolute: []u8,
    reader: decode.Reader,
    settings: import_settings.Settings,
    made: bool = false,

    fn of(node: *loader_mod.Job) *Job {
        return @alignCast(@fieldParentPtr("node", node));
    }

    fn run(node: *loader_mod.Job, io: std.Io) void {
        const self = of(node);
        const allocator = self.cooker.allocator;
        const source = decode.Source{
            .io = io,
            .reader = self.reader,
            .allocator = allocator,
            .prepare = .{ .arrange = false, .textures = .cook },
            .stop = &self.cooker.stop,
        };
        if (self.role) |role| {
            var decoded = decode.decodeMap(source, self.key, self.absolute, self.settings, role) orelse return;
            defer decoded.deinit(allocator);
            self.made = decoded.chain.coding != .rgba8;
        } else {
            var decoded = decode.decodeModel(source, self.key, self.absolute, self.settings) orelse return;
            defer decoded.deinit(allocator);
            for (decoded.images) |image| {
                if (image) |chain| self.made = self.made or chain.coding != .rgba8;
            }
        }
    }

    pub fn destroy(self: *Job) void {
        const allocator = self.cooker.allocator;
        allocator.free(self.key);
        allocator.free(self.absolute);
        allocator.destroy(self);
    }
};
