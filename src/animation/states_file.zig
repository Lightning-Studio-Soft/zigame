//! **Machine files, by path** (docs/RENDERING.md → "Animation" → "State
//! machines"): the state machines the session's characters name, read on
//! first use and kept until the file changes — the way the session's models
//! are (`library.zig`, which holds one of these). A file that will not read
//! is warned about once, with the reason, and remembered until it changes;
//! a character naming it stays as it is.
const std = @import("std");
const asset_path = @import("../assets/asset_path.zig");
const blocking_io = @import("../util/blocking_io.zig");
const machine_mod = @import("states_machine.zig");
const log = @import("../util/log.zig").scoped(.animation);

const Allocator = std.mem.Allocator;
pub const Machine = machine_mod.Machine;

pub const Cache = struct {
    entries: std.StringHashMapUnmanaged(*Machine) = .empty,
    /// Paths that failed, so a bad file warns once and not sixty times a second.
    failed: std.StringHashMapUnmanaged(void) = .empty,

    pub fn deinit(self: *Cache, allocator: Allocator) void {
        self.clear(allocator);
        self.entries.deinit(allocator);
        self.failed.deinit(allocator);
    }

    /// Forget every machine and every failure.
    pub fn clear(self: *Cache, allocator: Allocator) void {
        var entries = self.entries.iterator();
        while (entries.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.destroy(entry.value_ptr.*);
        }
        self.entries.clearRetainingCapacity();
        var failures = self.failed.keyIterator();
        while (failures.next()) |key| allocator.free(key.*);
        self.failed.clearRetainingCapacity();
    }

    /// The file at `path` changed: read it afresh next time.
    pub fn invalidate(self: *Cache, allocator: Allocator, path: []const u8) void {
        if (self.entries.fetchRemove(path)) |removed| {
            allocator.free(removed.key);
            allocator.destroy(removed.value);
        }
        if (self.failed.fetchRemove(path)) |removed| allocator.free(removed.key);
    }

    /// The machine at `path` (project-relative), read from under `root` the
    /// first time; null when it cannot be had.
    pub fn get(self: *Cache, allocator: Allocator, root: []const u8, path: []const u8) ?*const Machine {
        if (path.len == 0) return null;
        if (self.entries.get(path)) |machine| return machine;
        if (self.failed.contains(path)) return null;
        const machine = load(allocator, root, path) catch |err| {
            if (err != error.NoProject) log.warn("{s}: animation state machine not read ({s})", .{ path, @errorName(err) });
            self.noteFailure(allocator, path);
            return null;
        };
        self.keep(allocator, path, machine) catch {
            allocator.destroy(machine);
            return null;
        };
        return machine;
    }

    /// Put a machine under `path` as if read from it (tests, and a host
    /// holding the file in memory).
    pub fn put(self: *Cache, allocator: Allocator, path: []const u8, machine: Machine) error{OutOfMemory}!void {
        self.invalidate(allocator, path);
        const copy = try allocator.create(Machine);
        copy.* = machine;
        self.keep(allocator, path, copy) catch |err| {
            allocator.destroy(copy);
            return err;
        };
    }

    fn keep(self: *Cache, allocator: Allocator, path: []const u8, machine: *Machine) error{OutOfMemory}!void {
        const key = try allocator.dupe(u8, path);
        self.entries.put(allocator, key, machine) catch |err| {
            allocator.free(key);
            return err;
        };
    }

    fn noteFailure(self: *Cache, allocator: Allocator, path: []const u8) void {
        const key = allocator.dupe(u8, path) catch return;
        self.failed.put(allocator, key, {}) catch allocator.free(key);
    }
};

const LoadError = error{ NoProject, OutsideProject, InvalidJson, InvalidField, OutOfMemory } || std.Io.Dir.ReadFileAllocError;

fn load(allocator: Allocator, root: []const u8, path: []const u8) LoadError!*Machine {
    if (root.len == 0) return error.NoProject;
    const absolute = (try asset_path.joinUnder(allocator, root, path)) orelse return error.OutsideProject;
    defer allocator.free(absolute);
    const text = try std.Io.Dir.cwd().readFileAlloc(blocking_io.io(), absolute, allocator, .limited(machine_mod.max_bytes));
    defer allocator.free(text);
    const machine = try allocator.create(Machine);
    errdefer allocator.destroy(machine);
    var diag: machine_mod.Diag = .{};
    machine_mod.parse(allocator, text, machine, &diag) catch |err| {
        if (err != error.OutOfMemory) log.warn("{s}: {s}", .{ path, diag.message() });
        return err;
    };
    if (diag.left_out.count > 0) log.warn("{s}: {f}", .{ path, &diag.left_out });
    return machine;
}

test {
    _ = @import("states_file_tests.zig");
}
