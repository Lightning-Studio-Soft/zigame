//! **The effects a session knows, by name** (docs/EFFECTS.md -> "Where an
//! effect comes from"): the project's own `effects/<name>.effect.json` first,
//! then the ready set the engine carries (`ready.zig`). A file is read when
//! something first plays it and kept until it changes; one that will not
//! read says why once, not sixty times a second.
//!
//! What plays holds a `Variant`: the definition with one set of settings in
//! it, made ready. A hundred copies with the same colour share one.
const std = @import("std");
const asset_path = @import("../assets/asset_path.zig");
const blocking_io = @import("../util/blocking_io.zig");
const definition_mod = @import("definition.zig");
const format = @import("format.zig");
const settings_mod = @import("settings.zig");
const compile_mod = @import("compile.zig");
const params = @import("params.zig");
const played = @import("played.zig");
const ready = @import("ready.zig");
const log = @import("../util/log.zig").scoped(.effects);

const Allocator = std.mem.Allocator;
const Definition = definition_mod.Definition;

/// Where a project's effects live, and what each file ends in.
pub const folder = "effects";
pub const extension = ".effect.json";
/// Variants nobody plays that are kept for the next one who asks.
const idle_variants = 64;

/// The file `name` names, from the project's root: `fire` is
/// `effects/fire.effect.json`, `boss/slam` a file in a folder of it; a name
/// that ends as a file does is the path itself. Null when it does not fit.
pub fn pathOf(name: []const u8, buffer: []u8) ?[]const u8 {
    if (name.len == 0) return null;
    if (std.mem.endsWith(u8, name, extension)) {
        if (name.len > buffer.len) return null;
        @memcpy(buffer[0..name.len], name);
        std.mem.replaceScalar(u8, buffer[0..name.len], '\\', '/');
        return buffer[0..name.len];
    }
    return std.fmt.bufPrint(buffer, folder ++ "/{s}" ++ extension, .{name}) catch null;
}

/// The name a file is played by, or null when `path` is no effect file.
pub fn nameOf(path: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, path, extension)) return null;
    const stem = path[0 .. path.len - extension.len];
    if (stem.len == 0) return null;
    if (std.mem.startsWith(u8, stem, folder ++ "/") and stem.len > folder.len + 1) return stem[folder.len + 1 ..];
    return path;
}

/// The most files `listFiles` names, and how many folders deep it looks: a
/// stranger's project is not walked for ever.
const most_files = 4096;
const most_folders = 4;

/// The effects the project at `root` has files for, by name, in order. Free
/// each and the list with `freeNames`.
pub fn listFiles(allocator: Allocator, root: []const u8) error{OutOfMemory}![][]u8 {
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    if (root.len > 0) if (try asset_path.joinUnder(allocator, root, folder)) |absolute| {
        defer allocator.free(absolute);
        try listInto(allocator, &names, absolute, "", 0);
    };
    std.mem.sort([]u8, names.items, {}, lessThan);
    return names.toOwnedSlice(allocator);
}

pub fn freeNames(allocator: Allocator, names: [][]u8) void {
    for (names) |name| allocator.free(name);
    allocator.free(names);
}

fn lessThan(_: void, left: []u8, right: []u8) bool {
    return std.mem.lessThan(u8, left, right);
}

fn listInto(allocator: Allocator, names: *std.ArrayList([]u8), absolute: []const u8, prefix: []const u8, depth: u32) error{OutOfMemory}!void {
    const io = blocking_io.io();
    var dir = std.Io.Dir.cwd().openDir(io, absolute, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var entries = dir.iterate();
    while (entries.next(io) catch null) |entry| {
        if (names.items.len >= most_files) return;
        const slash = if (prefix.len > 0) "/" else "";
        if (entry.kind == .directory and depth < most_folders) {
            const inner = try std.fs.path.join(allocator, &.{ absolute, entry.name });
            defer allocator.free(inner);
            const under = try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ prefix, slash, entry.name });
            defer allocator.free(under);
            try listInto(allocator, names, inner, under, depth + 1);
        } else if (entry.kind == .file and std.mem.endsWith(u8, entry.name, extension)) {
            const own = entry.name[0 .. entry.name.len - extension.len];
            if (own.len == 0) continue;
            const name = try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ prefix, slash, own });
            names.append(allocator, name) catch |err| {
                allocator.free(name);
                return err;
            };
        }
    }
}

/// One file (or ready effect), read.
pub const Entry = struct {
    arena: std.heap.ArenaAllocator,
    name: []const u8,
    /// The project file it came from; empty for the ready set.
    path: []const u8,
    definition: *Definition,
    /// Seconds from its start until nothing of it is left; null loops.
    lasts: ?f32 = null,
    /// The same for one that goes once through and no further, whether it
    /// loops or not, and the seconds until nothing of it moves any more.
    once: f32 = 0,
    moves: f32 = 0,
    /// Metres from its place to the farthest anything of it gets, at its own
    /// size: a guess on the large side.
    reach: f32 = 0,
    /// All of that with what its particles play counted in (`played.wholeOf`),
    /// and how many effects had been read when it was worked out.
    whole: played.Whole = .{},
    whole_at: u32 = 0,
    /// A number no other reading of any file has.
    id: u64 = 0,
    /// The variants made from it that are still held.
    holders: u32 = 0,
    /// The file changed: nobody new gets it, and the last holder frees it.
    stale: bool = false,

    fn destroy(self: *Entry, allocator: Allocator) void {
        self.arena.deinit();
        allocator.destroy(self);
    }
};

/// A definition with its settings in it, ready to run.
pub const Variant = struct {
    arena: std.heap.ArenaAllocator,
    entry: *Entry,
    values: settings_mod.Values,
    definition: *const Definition,
    compiled: *const compile_mod.Compiled,
    /// A number no other variant of this process has: what a renderer keeps
    /// its tables by.
    id: u64,
    holders: u32 = 0,
    /// When it was last let go, for the oldest to go first.
    let_go: u64 = 0,

    pub fn name(self: *const Variant) []const u8 {
        return self.entry.name;
    }
};

var next_id: std.atomic.Value(u32) = .init(1);

/// Why an effect cannot be had, and whether the log says so already.
const Failure = struct { why: []const u8, told: bool };

pub const Library = struct {
    allocator: Allocator,
    /// The project's folder; empty has no files, only the ready set.
    root: []const u8 = "",
    entries: std.StringHashMapUnmanaged(*Entry) = .empty,
    /// Names that would not read and why, so each is told once.
    failed: std.StringHashMapUnmanaged(Failure) = .empty,
    variants: std.ArrayList(*Variant) = .empty,
    clock: u64 = 0,
    /// Moves when a file changed: what playing effects look at to start anew.
    revision: u32 = 0,
    /// How many effects have been read: when it moves, whoever draws gets
    /// ready for the new ones.
    read_count: u32 = 0,
    /// Nothing is told in the log.
    quiet: bool = false,
    /// The scripts, prefabs and cues that were looked through in this level
    /// for the effects they name, and how many files deep (`ahead_files.zig`).
    looked: std.StringHashMapUnmanaged(u32) = .empty,
    /// How many files that has read from the disk.
    looked_into: u32 = 0,

    pub fn init(allocator: Allocator, root: []const u8) Library {
        return .{ .allocator = allocator, .root = root };
    }

    /// Every holder must have let go.
    pub fn deinit(self: *Library) void {
        self.clear();
        for (self.variants.items) |variant| self.destroyVariant(variant);
        self.variants.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.failed.deinit(self.allocator);
        self.forgetLooked();
        self.looked.deinit(self.allocator);
    }

    /// Another level begins, or one of the files that were looked through is
    /// another now: whoever names an effect is looked through again.
    pub fn forgetLooked(self: *Library) void {
        var names = self.looked.keyIterator();
        while (names.next()) |name| self.allocator.free(name.*);
        self.looked.clearRetainingCapacity();
    }

    /// The effect called `name`, read now if it has not been; null when there
    /// is none or it will not read (`whyNot` says why).
    pub fn get(self: *Library, name: []const u8) ?*Entry {
        if (self.entries.get(name)) |entry| return entry;
        if (name.len == 0) return null;
        if (self.failed.getPtr(name)) |failure| {
            self.tell(name, failure);
            return null;
        }
        var why: format.Diag = .{};
        const entry = self.load(name, &why) catch |err| {
            if (err == error.OutOfMemory) return null;
            // (Outside a project there is no file to miss.)
            self.noteFailure(name, why.message(), self.root.len == 0 and err != error.InvalidEffect);
            if (self.failed.getPtr(name)) |failure| self.tell(name, failure);
            return null;
        };
        self.entries.put(self.allocator, entry.name, entry) catch {
            entry.destroy(self.allocator);
            return null;
        };
        self.read_count += 1;
        self.expectPlayed(entry.definition, 1);
        return entry;
    }

    /// `name` may play soon: read it now, so whoever draws can get ready for
    /// it before it does. One that cannot be read says so when it is played.
    pub fn expect(self: *Library, name: []const u8) void {
        self.expectAt(name, 0);
    }

    fn expectAt(self: *Library, name: []const u8, depth: u32) void {
        if (name.len == 0 or self.entries.contains(name) or self.failed.contains(name)) return;
        var why: format.Diag = .{};
        const entry = self.load(name, &why) catch return;
        self.entries.put(self.allocator, entry.name, entry) catch return entry.destroy(self.allocator);
        self.read_count += 1;
        self.expectPlayed(entry.definition, depth + 1);
    }

    /// What the particles of `definition` play is read with it, as far as one
    /// may follow from another.
    fn expectPlayed(self: *Library, definition: *const Definition, depth: u32) void {
        if (depth > played.most_deep) return;
        var names: played.Names = .of(definition);
        while (names.next()) |name| self.expectAt(name, depth);
    }

    /// `get`, and a file that will not read is not told in the log: the check
    /// and the drawer have their own way of saying so. `get` still tells it.
    pub fn getQuietly(self: *Library, name: []const u8) ?*Entry {
        const told = self.quiet;
        self.quiet = true;
        defer self.quiet = told;
        return self.get(name);
    }

    /// The entry whose `id` is `id`, when it is still the one to be had.
    pub fn byId(self: *const Library, id: u64) ?*Entry {
        var entries = self.entries.valueIterator();
        while (entries.next()) |entry| if (entry.*.id == id) return entry.*;
        return null;
    }

    /// Why `name` cannot be had, after `get` said so.
    pub fn whyNot(self: *const Library, name: []const u8) []const u8 {
        return if (self.failed.get(name)) |failure| failure.why else "there is no such effect";
    }

    /// Whether `name` has a file that `get` could not read, which is another
    /// thing than no effect of that name.
    pub fn broken(self: *const Library, name: []const u8) bool {
        if (!self.failed.contains(name)) return false;
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const path = pathOf(name, &buffer) orelse return false;
        const absolute = (asset_path.joinUnder(self.allocator, self.root, path) catch return false) orelse return false;
        defer self.allocator.free(absolute);
        std.Io.Dir.cwd().access(blocking_io.io(), absolute, .{}) catch return false;
        return true;
    }

    /// Put an effect under `name` as if read from a file (a test, a preview
    /// of a file not written yet).
    pub fn put(self: *Library, name: []const u8, text: []const u8, why: *format.Diag) format.Error!*Entry {
        const entry = try self.make(name, "", text, why);
        errdefer entry.destroy(self.allocator);
        self.invalidate(name);
        try self.entries.put(self.allocator, entry.name, entry);
        self.read_count += 1;
        self.expectPlayed(entry.definition, 1);
        return entry;
    }

    const LoadError = error{ InvalidEffect, OutOfMemory, NotThere };

    fn load(self: *Library, name: []const u8, why: *format.Diag) LoadError!*Entry {
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const path = pathOf(name, &buffer) orelse {
            why.set("the name is too long", .{});
            return error.NotThere;
        };
        if (try self.read(path, why)) |text| {
            defer self.allocator.free(text);
            return self.make(name, path, text, why);
        }
        if (ready.find(name)) |own| return self.make(name, "", own.text, why);
        why.set("there is no {s} in the project and no ready effect of that name", .{path});
        return error.NotThere;
    }

    /// The project file at `path`, or null when it is not there.
    fn read(self: *Library, path: []const u8, why: *format.Diag) LoadError!?[]u8 {
        if (self.root.len == 0) return null;
        const absolute = (try asset_path.joinUnder(self.allocator, self.root, path)) orelse {
            why.set("{s} is outside the project", .{path});
            return error.InvalidEffect;
        };
        defer self.allocator.free(absolute);
        return std.Io.Dir.cwd().readFileAlloc(blocking_io.io(), absolute, self.allocator, .limited(format.max_bytes)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound, error.NotDir => null,
            error.StreamTooLong => {
                why.set("{s} is larger than an effect file may be ({d} bytes)", .{ path, format.max_bytes });
                return error.InvalidEffect;
            },
            else => {
                why.set("{s} cannot be read ({s})", .{ path, @errorName(err) });
                return error.InvalidEffect;
            },
        };
    }

    fn make(self: *Library, name: []const u8, path: []const u8, text: []const u8, why: *format.Diag) format.Error!*Entry {
        const entry = try self.allocator.create(Entry);
        errdefer self.allocator.destroy(entry);
        entry.* = .{ .arena = .init(self.allocator), .name = "", .path = "", .definition = undefined };
        errdefer entry.arena.deinit();
        const arena = entry.arena.allocator();
        entry.name = try arena.dupe(u8, name);
        entry.path = try arena.dupe(u8, path);
        // Parsed apart, so only the definition stays.
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const parsed = try format.parse(scratch.allocator(), text, why);
        entry.definition = try format.clone(arena, parsed);
        entry.id = next_id.fetchAdd(1, .monotonic);
        const compiled = try compile_mod.compile(scratch.allocator(), parsed);
        entry.once = secondsOf(if (parsed.loop) compiled.length +| compiled.hold else compiled.duration(false));
        entry.moves = secondsOf(if (parsed.loop) compiled.length else compiled.length +| compiled.moves);
        if (!parsed.loop) entry.lasts = entry.once;
        entry.reach = compiled.reach * parsed.size;
        return entry;
    }

    fn secondsOf(steps: u32) f32 {
        return @as(f32, @floatFromInt(steps)) * params.step_seconds;
    }

    /// Say in the log why `name` cannot be had, once: whoever asked first may
    /// have asked quietly, as the drawer does of a reaction it shows.
    fn tell(self: *const Library, name: []const u8, failure: *Failure) void {
        if (self.quiet or failure.told) return;
        failure.told = true;
        log.warn("effect {s}: {s}", .{ name, failure.why });
    }

    fn noteFailure(self: *Library, name: []const u8, why: []const u8, told: bool) void {
        const key = self.allocator.dupe(u8, name) catch return;
        const reason = self.allocator.dupe(u8, why) catch {
            self.allocator.free(key);
            return;
        };
        self.failed.put(self.allocator, key, .{ .why = reason, .told = told }) catch {
            self.allocator.free(key);
            self.allocator.free(reason);
        };
    }

    /// The effect called `name` changed: read it afresh next time. What plays
    /// keeps what it has until the system swaps it.
    pub fn invalidate(self: *Library, name: []const u8) void {
        self.revision +%= 1;
        if (self.entries.fetchRemove(name)) |removed| {
            removed.value.stale = true;
            self.dropIdle(removed.value);
            if (removed.value.holders == 0) removed.value.destroy(self.allocator);
        }
        if (self.failed.fetchRemove(name)) |removed| {
            self.allocator.free(removed.key);
            self.allocator.free(removed.value.why);
        }
    }

    /// The file at `path` changed. True when it is an effect's.
    pub fn fileChanged(self: *Library, path: []const u8) bool {
        const name = nameOf(path) orelse return false;
        self.invalidate(name);
        // The same file under its path, when something plays it by that.
        if (!std.mem.eql(u8, name, path)) self.invalidate(path);
        return true;
    }

    /// Forget every effect and every failure.
    pub fn clear(self: *Library) void {
        self.revision +%= 1;
        var entries = self.entries.valueIterator();
        while (entries.next()) |entry| {
            entry.*.stale = true;
            self.dropIdle(entry.*);
            if (entry.*.holders == 0) entry.*.destroy(self.allocator);
        }
        self.entries.clearRetainingCapacity();
        var failures = self.failed.iterator();
        while (failures.next()) |failure| {
            self.allocator.free(failure.key_ptr.*);
            self.allocator.free(failure.value_ptr.why);
        }
        self.failed.clearRetainingCapacity();
    }

    // ─── Variants ────────────────────────────────────────────────────────────

    /// `entry` with `values` in it, held for the caller until `release`.
    pub fn hold(self: *Library, entry: *Entry, values: *const settings_mod.Values) error{OutOfMemory}!*Variant {
        for (self.variants.items) |variant| {
            if (variant.entry != entry or !variant.values.eql(values)) continue;
            variant.holders += 1;
            return variant;
        }
        self.makeRoom();
        const variant = try self.allocator.create(Variant);
        errdefer self.allocator.destroy(variant);
        variant.* = .{
            .arena = .init(self.allocator),
            .entry = entry,
            .values = values.*,
            .definition = entry.definition,
            .compiled = undefined,
            .id = next_id.fetchAdd(1, .monotonic),
            .holders = 1,
        };
        errdefer variant.arena.deinit();
        const arena = variant.arena.allocator();
        if (!values.isPlain()) {
            const own = try format.clone(arena, entry.definition);
            settings_mod.apply(own, values);
            variant.definition = own;
        }
        variant.compiled = try compile_mod.compile(arena, variant.definition);
        try self.variants.append(self.allocator, variant);
        entry.holders += 1;
        return variant;
    }

    /// Give back what `hold` gave.
    pub fn release(self: *Library, variant: *Variant) void {
        variant.holders -= 1;
        self.clock += 1;
        variant.let_go = self.clock;
        if (variant.holders == 0 and variant.entry.stale) self.removeVariant(variant);
    }

    /// Let the variant longest unused go once too many wait.
    fn makeRoom(self: *Library) void {
        var idle: usize = 0;
        var oldest: ?*Variant = null;
        for (self.variants.items) |variant| {
            if (variant.holders > 0) continue;
            idle += 1;
            if (oldest == null or variant.let_go < oldest.?.let_go) oldest = variant;
        }
        if (idle >= idle_variants) self.removeVariant(oldest.?);
    }

    fn dropIdle(self: *Library, entry: *Entry) void {
        var index: usize = self.variants.items.len;
        // The entry must outlive the loop, whatever is let go in it.
        entry.holders += 1;
        while (index > 0) {
            index -= 1;
            const variant = self.variants.items[index];
            if (variant.entry == entry and variant.holders == 0) self.removeVariant(variant);
        }
        entry.holders -= 1;
    }

    fn removeVariant(self: *Library, variant: *Variant) void {
        for (self.variants.items, 0..) |other, index| {
            if (other != variant) continue;
            _ = self.variants.swapRemove(index);
            break;
        }
        self.destroyVariant(variant);
    }

    fn destroyVariant(self: *Library, variant: *Variant) void {
        const entry = variant.entry;
        variant.arena.deinit();
        self.allocator.destroy(variant);
        entry.holders -= 1;
        if (entry.stale and entry.holders == 0) entry.destroy(self.allocator);
    }
};

test {
    _ = @import("library_tests.zig");
}
